import AppKit
import Darwin
import Foundation

/// One project moved to the cloud, with the Claude Code sessions working in it.
struct Handover: Codable, Identifiable, Equatable {
    struct Session: Codable, Equatable {
        let id: String
        let title: String?
        /// The session's folder on the Mac.
        let directory: String
        /// That folder relative to the project root.
        let subpath: String
        let transcript: String
        /// The transcript's size at hand-over; the cloud's turns come after it.
        let transcriptBytes: Int
        var handle: String?
        /// Missing in hand-overs saved before Conductor support: terminal.
        var harness: AgentHarness? = nil
        /// The Conductor chat to open when it's back.
        var conductorChat: ConductorChat? = nil
        /// How Claude's run in the cloud ended, or nil while it's working.
        var ending: Ending? = nil

        func leaving(transcriptBytes: Int) -> Session {
            Session(id: id, title: title, directory: directory, subpath: subpath, transcript: transcript, transcriptBytes: transcriptBytes,
                    handle: handle, harness: harness, conductorChat: conductorChat, ending: ending)
        }
    }

    enum Ending: String, Codable {
        case finished
        /// Out of budget, an error, or the cloud computer shut down under it.
        case stopped
    }

    enum State: String, Codable { case leaving, inCloud, returning, failed }

    let id: String
    let startedAt: Date
    var machine: CloudMachine?
    let snapshot: ProjectSnapshot
    var remoteRoot: String?
    var sessions: [Session]
    var state: State
    var error: String?
    /// Moved with a button rather than by closing the lid, so it stays in the
    /// cloud until you bring it back. Missing in older saved hand-overs.
    var byHand: Bool? = nil

    var projectName: String { (snapshot.root as NSString).lastPathComponent }

    /// Every session in this hand-over has finished or stopped in the cloud.
    var allSessionsEnded: Bool { !sessions.isEmpty && sessions.allSatisfy { $0.ending != nil } }

    /// Claude is done in the cloud and the work is waiting to come home.
    var hasEnded: Bool { state == .inCloud && allSessionsEnded }

    /// Whether opening the lid brings it back.
    var returnsWithLid: Bool { byHand != true || state == .failed }
}

/// Injectable environment seam for `CloudHandoverCenter` so the full state
/// machine (hand-over, partial failures, crash recovery, retries, discard)
/// can be verified in deterministic unit tests without live VMs or Keychain.
struct CloudEnvironment {
    var stateURL: URL
    var isEnabled: () -> Bool
    var providerKind: () -> CloudProviderKind
    var makeProvider: (CloudProviderKind) async throws -> CloudProvider
    var claudeToken: () -> String?
    /// Why the saved Claude Code token can't be used, or nil when it can.
    var tokenProblem: () -> CloudError?
    var candidates: () -> [LiveClaudeSession]
    var transcriptFor: (String, String) -> URL?
    var terminateLocal: ([pid_t]) async -> Void
    /// Session, folder, app and the message to send it.
    var reopen: (String, String, AgentHarness, String?) -> Void
    var playCue: (CloudCue.Kind) -> Void
    var recordUsage: () -> Void
    /// How many sessions moved, where to, and whether it was by hand.
    var announceHandover: (Int, String, Bool) -> Void
    var announceBlocked: (String) -> Void
    var announceNote: (CloudNote) -> Void
    var announceReturnFailed: (String, String) -> Void
    var rejectToken: () -> Void
    var retryDelay: (Double) async -> Void
    var shouldReopen: () -> Bool
    /// How long macOS waits before it sleeps once it's said so, and how much
    /// of that switching one project over needs: stopping Claude, sending
    /// what changed since the copy and starting Claude there.
    var sleepHold: TimeInterval = LidMonitor.sleepHold
    var switchOverTime: TimeInterval = 15

    @MainActor
    static var live: CloudEnvironment {
        CloudEnvironment(
            stateURL: {
                let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("WhatThePort", isDirectory: true)
                try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
                return support.appendingPathComponent("cloud-handovers.json")
            }(),
            isEnabled: { UserDefaults.standard.bool(forKey: Preferences.cloudEnabled) },
            providerKind: { CloudProviderKind(rawValue: UserDefaults.standard.string(forKey: Preferences.cloudProvider) ?? "") ?? .vercel },
            makeProvider: { kind in
                let credentials = CloudCredentials.load()
                return try await Task.detached { try kind.provider(credentials: credentials) }.value
            },
            claudeToken: { ClaudeToken.read() },
            tokenProblem: { ClaudeToken.state.problem },
            candidates: { LiveAgentSessions.claude().filter { $0.harness.canMove && $0.busy } },
            transcriptFor: { ClaudeTranscripts.transcript(for: $0, directory: $1) },
            terminateLocal: { pids in await CloudHandoverCenter.interrupt(pids) },
            reopen: { CloudHandoverCenter.reopen(sessionID: $0, directory: $1, harness: $2, prompt: $3) },
            playCue: { CloudCue.play($0) },
            recordUsage: { Usage.record(.cloudHandover) },
            announceHandover: { AlertCenter.shared.announceHandover(count: $0, provider: $1, byHand: $2) },
            announceBlocked: { AlertCenter.shared.announceHandoverBlocked($0) },
            announceNote: { AlertCenter.shared.announce($0) },
            announceReturnFailed: { AlertCenter.shared.announceReturnFailed(project: $0, reason: $1) },
            rejectToken: { ClaudeToken.reject() },
            retryDelay: { await cloudPause($0) },
            shouldReopen: { UserDefaults.standard.bool(forKey: Preferences.cloudReopen) }
        )
    }
}

/// Moves busy Claude Code sessions, in a terminal or in Conductor, to a cloud
/// computer when the lid closes and brings them back when it opens, or one
/// project at a time from the popover, where they stay until you bring them
/// back. Needs a provider key and a Claude Code token from Settings → Cloud;
/// watching the lid is off until someone turns it on there.
@MainActor
final class CloudHandoverCenter: ObservableObject {
    static let shared = CloudHandoverCenter()

    enum Phase: Equatable { case idle, leaving, inCloud, returning }

    @Published private(set) var handovers: [Handover] = []
    @Published private(set) var phase: Phase = .idle

    /// What a hand-over is doing right now, for the popover's Cloud rows.
    enum Step: Equatable {
        case starting
        case copying(project: String)
        case launching
    }

    @Published private(set) var step: Step?
    /// The last thing that went wrong, shown in Settings and the popover.
    @Published private(set) var problem: String?
    /// What happened to each conversation, until it's opened or dismissed. Newest first.
    @Published private(set) var notes: [CloudNote] = []
    /// Set while Settings → Cloud rehearses closing the lid: the lid does
    /// nothing real, so trying it out never moves a session.
    @Published var rehearsing = false

    private let env: CloudEnvironment
    private let lid = LidMonitor()
    private var machines: [String: CloudMachine] = [:]
    private(set) var pendingCleanups: [PendingCleanup] = []
    private var work: Task<Void, Never>?
    /// Called when the current hand-over or return finishes, such as macOS
    /// waiting to sleep.
    private var waiters: [() -> Void] = []
    /// Asked for while other work was on the move, so it runs once that's done.
    /// The projects to bring back: the lid opened, or someone pressed a button.
    @Published private var returnNext: ((Handover) -> Bool)?
    /// The lid closed while a chosen project was moving: take the rest after.
    private var leaveNext: Reason?
    /// Projects picked by hand to move after the current one.
    @Published private var moveNext: Set<String> = []
    /// Roots of the projects being moved right now; nil while not moving, or
    /// when everything that's working is going.
    @Published private(set) var movingRoots: Set<String>?
    /// Roots whose files are being copied to the cloud while Claude still works locally.
    @Published private(set) var copyingRoots: Set<String> = []
    /// What the last return tried, so a queued one doesn't try it again.
    private var attempted: Set<String> = []
    /// When macOS stops waiting for a hand-over, once it's said it will sleep.
    private var sleepsAt: Date?
    private var progressTimer: Timer?
    private var checkedProgressAt = Date.distantPast
    private var checkingProgress = false
    /// A machine being shut down because everything on it has finished. Moves
    /// and returns wait for it rather than find the machine half stopped.
    private var stopping: Task<Void, Never>?
    private enum StopState { case trying(since: Date), stopped }
    /// Stop progress for machines with only finished work, by id. Cleared when one may wake again.
    private var stopStates: [String: StopState] = [:]
    /// Two hours of stop retries: a machine nobody stops ends by itself by then.
    private static let stopRetryWindow: TimeInterval = 2 * 60 * 60
    /// Machines whose last hand-over was discarded while other work was moving.
    private var pendingStops: [CloudMachine] = []

    /// Whether work is on its way to or from the cloud right now.
    var isMovingWork: Bool { work != nil }

    /// Whether relaunching now would cut a hand-over short: work is on the move,
    /// or running in the cloud, which launching brings back (`applySettings`).
    /// One that failed to come back doesn't count, since launching retries it,
    /// and neither does one moved by hand, which launching leaves in the cloud.
    var isHandingOver: Bool { isMovingWork || handovers.contains { $0.state != .failed && $0.byHand != true } }

    struct PendingCleanup: Codable, Equatable {
        let handoverID: String
        let machine: CloudMachine
        var sessions: [String]
    }

    private struct SavedState: Codable {
        var machines: [String: CloudMachine]
        var handovers: [Handover]
        var pendingCleanups: [PendingCleanup]
        var notes: [CloudNote]

        init(machines: [String: CloudMachine], handovers: [Handover], pendingCleanups: [PendingCleanup] = [], notes: [CloudNote] = []) {
            self.machines = machines
            self.handovers = handovers
            self.pendingCleanups = pendingCleanups
            self.notes = notes
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            machines = try container.decode([String: CloudMachine].self, forKey: .machines)
            handovers = try container.decode([Handover].self, forKey: .handovers)
            pendingCleanups = (try? container.decodeIfPresent([PendingCleanup].self, forKey: .pendingCleanups)) ?? []
            notes = (try? container.decodeIfPresent([CloudNote].self, forKey: .notes)) ?? []
        }
    }

    init(environment: CloudEnvironment? = nil, observeLid: Bool = true) {
        self.env = environment ?? .live
        if let data = try? Data(contentsOf: env.stateURL), let saved = try? JSONDecoder().decode(SavedState.self, from: data) {
            machines = saved.machines
            pendingCleanups = saved.pendingCleanups
            notes = saved.notes.filter { $0.date > Date().addingTimeInterval(-Self.noteLifetime) }
            // Any handover stuck in `.returning` from a prior crash must be
            // reset to `.inCloud` so relaunch recovery and UI controls never wedge.
            var recovered = false
            handovers = saved.handovers.map { item in
                guard item.state == .returning else { return item }
                recovered = true
                var copy = item
                copy.state = .inCloud
                // It was on its way home, so launching finishes the trip.
                copy.byHand = nil
                return copy
            }
            if recovered { save() }
        }
        phase = handovers.contains { $0.state == .inCloud || $0.state == .leaving || $0.state == .failed } ? .inCloud : .idle
        if observeLid {
            lid.onClosing = { [weak self] in
                guard let self, !self.rehearsing else { return }
                self.handOver(reason: .lidClosing)
            }
            lid.onSleep = { [weak self] done in
                guard let self, !self.rehearsing else { return done() }
                self.handOver(reason: .sleeping, completion: done)
            }
            lid.onOpened = { [weak self] in
                guard let self, !self.rehearsing else { return }
                self.lidOpened()
            }
            let timer = Timer(timeInterval: 120, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { _ = Task { await self?.checkProgress() } }
            }
            timer.tolerance = 20
            RunLoop.main.add(timer, forMode: .common)
            progressTimer = timer
        }
    }

    deinit { progressTimer?.invalidate() }

    /// Awaits any active handover or return task (used by tests).
    func waitForIdle() async {
        while let current = work {
            await current.value
        }
    }

    // MARK: - Settings

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: Preferences.cloudEnabled) }
    static var providerKind: CloudProviderKind {
        CloudProviderKind(rawValue: UserDefaults.standard.string(forKey: Preferences.cloudProvider) ?? "") ?? .vercel
    }

    /// Starts or stops watching the lid to match Settings. Work already in
    /// the cloud still comes back when it's turned off.
    func applySettings(launching: Bool = false) {
        if env.isEnabled() || !handovers.isEmpty {
            lid.start(useAngle: env.isEnabled() && UserDefaults.standard.bool(forKey: Preferences.cloudLidAngle))
        } else {
            lid.stop()
        }
        // Work left in the cloud by a crash or a quit comes back at launch,
        // unless it was moved by hand and got there in one piece.
        let returns: (Handover) -> Bool = { $0.returnsWithLid || $0.state == .leaving }
        if launching, handovers.contains(where: returns), work == nil {
            bringBack(where: returns)
        } else if launching, !pendingCleanups.isEmpty, work == nil {
            Task { [weak self] in await self?.drainPendingCleanups() }
        }
    }

    var hasAngleSensor: Bool { lid.hasAngleSensor }

    /// What's missing before a hand-over can run, or nil when ready.
    static func missingSetup() -> String? {
        let kind = providerKind
        do { _ = try kind.provider(credentials: .load()) } catch { return error.localizedDescription }
        return ClaudeToken.state.problem?.localizedDescription
    }

    /// Claude Code sessions in a terminal or Conductor that are working right now.
    static func candidates() -> [LiveClaudeSession] {
        LiveAgentSessions.claude().filter { $0.harness.canMove && $0.busy }
    }

    // MARK: - Going

    enum Reason { case lidClosing, sleeping, manual }

    /// Moves every working session, or only those in the projects at `roots`.
    /// Anything already in the cloud stays there.
    func handOver(reason: Reason, roots: Set<String>? = nil, completion: (() -> Void)? = nil) {
        startHandOver(reason: reason, roots: roots, manualRoots: [], completion: completion)
    }

    private func startHandOver(reason: Reason, roots: Set<String>?, manualRoots: Set<String>, completion: (() -> Void)?) {
        if work != nil {
            if reason == .sleeping, sleepsAt == nil { sleepsAt = Date().addingTimeInterval(env.sleepHold) }
            // Sleep waits for whatever is on the move, whichever way it's going.
            if let completion { waiters.append(completion) }
            if reason == .manual {
                if let roots { moveNext.formUnion(roots) }
            } else {
                // Drop a queued return whenever the lid closes again or sleeps,
                // avoiding a bounce race after a brief reopen.
                returnNext = nil
                // What's moving may leave other sessions behind on the Mac.
                if env.isEnabled(), phase == .returning || movingRoots != nil {
                    leaveNext = leaveNext == .sleeping ? .sleeping : reason
                }
            }
            return
        }
        // Never leave a stale sleep deadline behind when no move starts.
        defer { if work == nil { sleepsAt = nil } }
        // A button works without the lid switch; the lid needs it.
        guard reason == .manual || env.isEnabled() else { completion?(); return }
        let sessions = env.candidates()
        guard !sessions.isEmpty else {
            if reason == .manual { problem = L10n.text("No Claude Code session is working right now") }
            completion?()
            return
        }
        if let missing = env.tokenProblem()?.localizedDescription {
            problem = missing
            if reason != .manual { env.announceBlocked(missing) }
            completion?()
            return
        }
        phase = .leaving
        movingRoots = roots
        problem = nil
        // macOS lets the app run while it holds this, then sleeps once it's released.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Moving agent sessions to the cloud")
        if let completion { waiters.append(completion) }
        if reason == .sleeping {
            if sleepsAt == nil { sleepsAt = Date().addingTimeInterval(env.sleepHold) }
        } else {
            sleepsAt = nil
        }
        work = Task { [weak self] in
            await self?.performHandOver(sessions, roots: roots, manualRoots: manualRoots, reason: reason)
            ProcessInfo.processInfo.endActivity(activity)
            self?.finishWork()
        }
    }

    private func performHandOver(_ live: [LiveClaudeSession], roots: Set<String>?, manualRoots: Set<String>, reason: Reason) async {
        await stopping?.value
        stopStates = [:]
        let kind = env.providerKind()
        let provider: CloudProvider
        let token: String
        do {
            provider = try await env.makeProvider(kind)
            guard let claude = env.claudeToken() else { throw CloudError.missingClaudeToken }
            token = claude
        } catch {
            fail(error)
            if reason != .manual { env.announceBlocked(error.localizedDescription) }
            return
        }
        // Group sessions by repository; sessions outside one stay on the Mac.
        let found = await Task.detached { MovableProjects.byRoot(live) }.value
        let chosen = found.filter { roots?.contains($0.key) ?? true }
        // Unpacking a project empties its folder in the cloud first, which would
        // lose the work of one already there, or of a repository inside it.
        let there = handovers.map(\.snapshot.root)
        let groups = chosen.filter { !Self.wouldReplace(there, with: $0.key) }
        guard !groups.isEmpty else {
            if let blocked = chosen.keys.sorted().first {
                if reason == .manual {
                    let existing = Self.replacedRoot(in: there, by: blocked) ?? blocked
                    problem = L10n.format("%@ is already in the cloud. Bring it back first.", (existing as NSString).lastPathComponent)
                }
            } else if roots != nil {
                problem = L10n.text("No Claude Code session is working right now")
            } else {
                problem = L10n.text("Only Claude Code sessions in a Git repository can move to the cloud.")
            }
            phase = handovers.isEmpty ? .idle : .inCloud
            return
        }

        // Only play the leaving chime and record usage once we know we have a
        // valid repo and credentials to attempt the hand-over.
        env.playCue(.leaving)
        env.recordUsage()

        // Nothing on the Mac stops until the cloud computer answers, so a
        // wrong key or no network leaves every session where it was.
        let machine: CloudMachine
        step = .starting
        do {
            machine = try await provider.wake(existing: machines[kind.rawValue], name: "whattheport", allowCreate: true)
            machines[kind.rawValue] = machine
            save()
        } catch {
            fail(error)
            if reason != .manual { env.announceBlocked(error.localizedDescription) }
            return
        }
        // Before anything starts: an old clean-up stops Claude in its
        // sessions, which may be the ones moving now.
        await drainPendingCleanups(preferring: (machine, provider))

        // Small projects first, so one large one can't keep the rest from
        // leaving before the Mac sleeps. A repository inside another waits for
        // the outer one, so unpacking the outer never empties the inner's folder.
        let roots = Array(groups.keys)
        let sizes = await Task.detached { Dictionary(uniqueKeysWithValues: roots.map { ($0, ProjectSnapshot.size(of: $0)) }) }.value
        var remaining = roots.sorted { (sizes[$0] ?? 0, $0) < (sizes[$1] ?? 0, $1) }
        var active: Set<String> = []
        var moves: [Move] = []
        let byHand = reason == .manual
        await withTaskGroup(of: (String, Move).self) { tasks in
            func startReady() {
                while active.count < Self.copiesAtOnce,
                      let index = remaining.firstIndex(where: { root in
                          !remaining.contains(where: { root.hasPrefix($0 + "/") }) &&
                          !active.contains(where: { root.hasPrefix($0 + "/") })
                      }) {
                    let root = remaining.remove(at: index)
                    guard let sessions = groups[root] else { continue }
                    active.insert(root)
                    let rootByHand = byHand || manualRoots.contains(root)
                    tasks.addTask { (root, await self.move(root: root, sessions: sessions, to: machine, provider: provider, token: token, byHand: rootByHand)) }
                }
            }
            startReady()
            while let (root, move) = await tasks.next() {
                active.remove(root)
                moves.append(move)
                startReady()
            }
        }

        await drainPendingCleanups(preferring: (machine, provider))
        // If nothing successfully started on this machine, stop it immediately so billing stops.
        let started = moves.reduce(0) { if case .moved(let count) = $1 { return $0 + count } else { return $0 } }
        if started == 0 && !isNeeded(machine) {
            try? await provider.stop(machine)
        }
        step = nil
        phase = handovers.isEmpty ? .idle : .inCloud
        if started > 0 { env.announceHandover(started, kind.name, byHand) }
        let stayed = moves.compactMap { move -> (project: String, reason: String)? in
            if case .stayed(let project, let error) = move { return (project, error.localizedDescription) } else { return nil }
        }
        if let first = stayed.first {
            problem = first.reason
            if reason != .manual { env.announceBlocked(stayed.map(\.project).sorted().joined(separator: ", ") + ": " + first.reason) }
        }
    }

    /// Projects copied at the same time. More would share the same upload
    /// speed and hold more archives in memory.
    private nonisolated static let copiesAtOnce = 3

    private enum Move {
        case moved(sessions: Int)
        /// Nothing was stopped: Claude is still working on the Mac.
        case stayed(project: String, error: Error)
        /// Claude was stopped and then couldn't start in the cloud.
        case stopped
        /// The lid opened again, or Claude finished, before it had to move.
        case notNeeded
    }

    /// Moves one project's sessions. Claude keeps working on the Mac while the
    /// project and conversations copy, which can take minutes. It's only
    /// stopped once they're there and there's time to finish, so a Mac that
    /// sleeps halfway leaves every chat as it was.
    private func move(root: String, sessions: [LiveClaudeSession], to machine: CloudMachine, provider: CloudProvider, token: String, byHand: Bool) async -> Move {
        let id = String(UUID().uuidString.prefix(8)).lowercased()
        let project = (root as NSString).lastPathComponent
        let resolvedRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        // Validate transcripts before touching local Claude so sessions we
        // can't move are never interrupted.
        let matched: [Candidate] = sessions.compactMap { session in
            guard Shell.isSafeSessionID(session.sessionID),
                  let transcript = env.transcriptFor(session.sessionID, session.directory) else { return nil }
            let resolvedDir = URL(fileURLWithPath: session.directory).resolvingSymlinksInPath().path
            let subpath = resolvedDir.hasPrefix(resolvedRoot + "/") ? String(resolvedDir.dropFirst(resolvedRoot.count + 1)) : ""
            return Candidate(session: session, transcript: transcript, subpath: subpath)
        }
        guard !matched.isEmpty else { return .notNeeded }
        let allIDs = matched.map(\.session.sessionID)

        // Saved before the upload, so a crash or a lost connection still
        // clears the copy from the cloud computer later.
        enqueueCleanup(handoverID: id, machine: machine, sessions: allIDs)
        let copied: ProjectSnapshot
        let conversations: [ConversationCopy]
        let remoteRoot: String
        copyingRoots.insert(root)
        do {
            step = .copying(project: project)
            let bundle: Data
            (copied, conversations, bundle) = try await Task.detached { try Self.firstBundle(id: id, root: root, sessions: matched) }.value
            let setup = try await provider.upload(archive: bundle, into: CloudScripts.inbox(id),
                                                  then: CloudScripts.setup(handover: id, root: root, branch: copied.branch,
                                                                           sessions: matched.map { ($0.session.sessionID, $0.subpath) }),
                                                  on: machine, timeout: 300)
            guard setup.succeeded, let path = setup.stdout.split(separator: "\n").last.map(String.init), path.hasPrefix("/") else {
                throw CloudError.commandFailed(String(setup.output.suffix(400)))
            }
            remoteRoot = path
        } catch {
            copyingRoots.remove(root)
            await runCleanupOrQueue(handoverID: id, machine: machine, sessions: allIDs, provider: provider)
            // Sleep cuts the connection, so its error would blame the network.
            return .stayed(project: project, error: hasTimeLeft(0) ? error : CloudError.outOfTime)
        }
        copyingRoots.remove(root)

        guard hasTimeLeft(env.switchOverTime) else {
            await runCleanupOrQueue(handoverID: id, machine: machine, sessions: allIDs, provider: provider)
            return .stayed(project: project, error: CloudError.outOfTime)
        }
        // Claude may have finished while its project copied, and then there's
        // nothing to carry on. Its process may also have been replaced, so
        // the ones stopped are the ones running now.
        let working = Dictionary(env.candidates().map { ($0.sessionID, $0) }) { $1 }
        let moving = matched.compactMap { item in
            working[item.session.sessionID].map { Candidate(session: $0, transcript: item.transcript, subpath: item.subpath) }
        }
        let cancelled = returnNext?(Handover(id: id, startedAt: Date(), machine: machine, snapshot: copied,
                                             remoteRoot: remoteRoot, sessions: [], state: .inCloud, error: nil,
                                             byHand: byHand ? true : nil)) == true
        guard !cancelled, !moving.isEmpty else {
            await runCleanupOrQueue(handoverID: id, machine: machine, sessions: allIDs, provider: provider)
            return .notNeeded
        }

        // From here the sessions are stopped, so every way out gives them back.
        // Read from each process's environment while it's still running.
        let chats = Dictionary(uniqueKeysWithValues: moving.map { ($0.session.sessionID, $0.session.conductorChat) })
        var handover = Handover(id: id, startedAt: Date(), machine: machine, snapshot: copied, remoteRoot: nil, sessions: moving.map { item in
            Handover.Session(id: item.session.sessionID, title: AgentSessionResolver.title(of: item.transcript) ?? item.session.name, directory: item.session.directory,
                             subpath: item.subpath, transcript: item.transcript.path, transcriptBytes: 0, handle: nil,
                             harness: item.session.harness, conductorChat: chats[item.session.sessionID] ?? nil)
        }, state: .leaving, error: nil, byHand: byHand ? true : nil)
        handovers.append(handover)
        save()
        // Stopped cleanly rather than suspended, so transcripts and files are
        // final and a crash can't leave frozen processes.
        await env.terminateLocal(moving.map(\.session.pid))
        do {
            let movingIDs = Set(moving.map(\.session.sessionID))
            let (snapshot, sizes, bundle) = try await Task.detached {
                try Self.finalBundle(id: id, root: root, since: copied, conversations: conversations.filter { movingIDs.contains($0.session) }, token: token)
            }.value
            handover = Handover(id: id, startedAt: handover.startedAt, machine: machine, snapshot: snapshot, remoteRoot: nil,
                                sessions: handover.sessions.map { $0.leaving(transcriptBytes: sizes[$0.id] ?? 0) }, state: .leaving, error: nil,
                                byHand: byHand ? true : nil)
            update(handover)
            step = .launching
            let finish = try await provider.upload(archive: bundle, into: CloudScripts.inbox(id),
                                                   then: CloudScripts.finish(handover: id, project: remoteRoot, sessions: handover.sessions.map(\.id),
                                                                             dropped: allIDs.filter { !movingIDs.contains($0) }),
                                                   on: machine, timeout: 120)
            guard finish.succeeded else { throw CloudError.commandFailed(String(finish.output.suffix(400))) }
        } catch {
            // Clean up any remote token/processes/files from this failed attempt,
            // or leave it queued if the sandbox is unreachable right now.
            await runCleanupOrQueue(handoverID: id, machine: machine, sessions: allIDs, provider: provider)
            giveBack(handover, because: hasTimeLeft(0) ? error : CloudError.interruptedBySleep)
            return .stopped
        }

        // Before the first one starts: from here Claude may be working there,
        // so whatever goes wrong its work is collected, never cleaned up.
        forgetCleanup(handoverID: id, machine: machine, running: Set(moving.map(\.session.sessionID)))
        handover.remoteRoot = remoteRoot
        handover.state = .inCloud
        update(handover)
        let handles = await withTaskGroup(of: (String, String?).self) { tasks in
            for session in handover.sessions {
                let directory = session.subpath.isEmpty ? remoteRoot : remoteRoot + "/" + session.subpath
                tasks.addTask {
                    (session.id, try? await provider.start(CloudScripts.run(handover: id, session: session.id, directory: directory, byHand: byHand), on: machine))
                }
            }
            return await tasks.reduce(into: [String: String]()) { $0[$1.0] = $1.1 }
        }
        for index in handover.sessions.indices { handover.sessions[index].handle = handles[handover.sessions[index].id] }
        update(handover)
        if handles.isEmpty {
            // None answered. That's no proof none started: the Mac may have
            // slept for hours before this. So bring back what's there.
            _ = await bringBack(handover)
            return .stopped
        }
        // One that didn't start comes back with the others, and its note says
        // so. Its token shouldn't wait there until then.
        for session in handover.sessions where session.handle == nil {
            _ = try? await provider.run(CloudScripts.removeToken(handover: id, session: session.id), on: machine, timeout: 30)
        }
        return .moved(sessions: handles.count)
    }

    /// A session on the Mac that can move, with what's needed to find it there.
    private struct Candidate: Sendable {
        let session: LiveClaudeSession
        let transcript: URL
        let subpath: String
    }

    /// Whether macOS will stay awake for another `seconds`. Until it says it's
    /// going to sleep there's always at least `sleepHold`.
    private func hasTimeLeft(_ seconds: TimeInterval) -> Bool {
        sleepsAt.map { $0.timeIntervalSinceNow >= seconds } ?? true
    }

    /// Gives back sessions that were stopped but never ran in the cloud, and
    /// says so: terminal ones open again, Conductor ones wait for a message.
    private func giveBack(_ handover: Handover, because error: Error) {
        handover.snapshot.release()
        handovers.removeAll { $0.id == handover.id }
        for session in handover.sessions {
            let harness = session.harness ?? .terminal
            env.reopen(session.id, session.directory, harness, CloudScripts.moveFailedPrompt)
            add(CloudNote(sessionID: session.id, project: handover.projectName, title: session.title, directory: session.directory, harness: harness,
                          conductorChat: session.conductorChat, kind: .couldNotMove, message: error.localizedDescription, changes: nil,
                          prompt: CloudScripts.moveFailedPrompt, reopened: harness == .terminal))
        }
        problem = error.localizedDescription
        save()
    }

    /// The project in `roots` whose cloud folder would be emptied by unpacking `root`, if any.
    nonisolated static func replacedRoot(in roots: [String], by root: String) -> String? {
        roots.first { $0 == root || $0.hasPrefix(root + "/") }
    }

    /// Whether moving the project at `root` would empty a folder in the cloud
    /// that one of `roots` is working in.
    nonisolated static func wouldReplace(_ roots: [String], with root: String) -> Bool {
        replacedRoot(in: roots, by: root) != nil
    }

    /// Whether anything on the machine still needs it running.
    private func isNeeded(_ machine: CloudMachine) -> Bool {
        handovers.contains { $0.machine == machine && !($0.allSessionsEnded && ($0.state == .inCloud || $0.state == .failed)) }
    }

    // MARK: - In the cloud

    /// Asks the cloud computers whether Claude is still working. Once every
    /// project on one has finished, the computer stops so it isn't billed while
    /// the work waits. Its disk keeps everything until you bring it back.
    func checkProgress(atMostEvery interval: TimeInterval = 0) async {
        guard work == nil, stopping == nil, !checkingProgress, Date().timeIntervalSince(checkedProgressAt) >= interval else { return }
        let working = handovers.filter { $0.state == .inCloud && $0.remoteRoot != nil && !$0.hasEnded }
        guard !working.isEmpty || handovers.contains(where: { $0.machine.map(shouldStop) ?? false }) else { return }
        checkingProgress = true
        defer {
            checkingProgress = false
            checkedProgressAt = Date()
        }
        var machines: [CloudMachine] = []
        for machine in working.compactMap(\.machine) where !machines.contains(machine) { machines.append(machine) }
        for machine in machines {
            guard let provider = try? await env.makeProvider(machine.provider) else { continue }
            let script = CloudScripts.progress(sessions: working.filter { $0.machine == machine }.flatMap(\.sessions).map(\.id))
            var result = try? await provider.run(script, on: machine, timeout: 60)
            if result == nil, work == nil, (try? await provider.wake(existing: machine, name: "whattheport", allowCreate: false)) != nil {
                // It had shut itself down. Claude's files say how far it got.
                result = try? await provider.run(script, on: machine, timeout: 60)
            }
            guard let result, result.succeeded else { continue }
            let endings = Self.endings(in: result.stdout)
            for var handover in handovers where handover.machine == machine && handover.state == .inCloud {
                // Skip any that moved or returned while we were asking.
                guard working.contains(where: { $0.id == handover.id }) else { continue }
                for index in handover.sessions.indices { handover.sessions[index].ending = endings[handover.sessions[index].id] }
                update(handover)
            }
        }
        // Includes any that couldn't be stopped last time, or before a relaunch.
        machines = []
        for machine in handovers.compactMap(\.machine) where !machines.contains(machine) { machines.append(machine) }
        for machine in machines where shouldStop(machine) {
            guard let provider = try? await env.makeProvider(machine.provider), work == nil, shouldStop(machine) else { continue }
            let stop = Task {
                let stopped = (try? await provider.stop(machine)) != nil
                if stopped {
                    stopStates[machine.id] = .stopped
                } else if stopStates[machine.id] == nil {
                    stopStates[machine.id] = .trying(since: Date())
                }
            }
            stopping = stop
            await stop.value
            stopping = nil
        }
    }

    /// Whether everything on the machine has finished but it may still be running.
    private func shouldStop(_ machine: CloudMachine) -> Bool {
        guard !isNeeded(machine) else { return false }
        switch stopStates[machine.id] {
        case nil: return true
        case .stopped: return false
        case .trying(let since): return Date().timeIntervalSince(since) < Self.stopRetryWindow
        }
    }

    /// The sessions `CloudScripts.progress` says are done, and how.
    nonisolated static func endings(in output: String) -> [String: Handover.Ending] {
        var endings: [String: Handover.Ending] = [:]
        for line in output.split(separator: "\n") {
            let words = line.split(separator: " ")
            if words.count == 2, let ending = Handover.Ending(rawValue: String(words[1])) { endings[String(words[0])] = ending }
        }
        return endings
    }

    /// Asks each Claude Code to stop like Ctrl-C would, then makes sure.
    static func interrupt(_ pids: [pid_t]) async {
        let valid = pids.filter { $0 > 1 && $0 != getpid() }
        for pid in valid { kill(pid, SIGINT) }
        for _ in 0..<8 where valid.contains(where: { kill($0, 0) == 0 }) { await cloudPause(0.25) }
        for pid in valid where kill(pid, 0) == 0 { kill(pid, SIGTERM) }
        for _ in 0..<4 where valid.contains(where: { kill($0, 0) == 0 }) { await cloudPause(0.25) }
        for pid in valid where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
    }

    /// The project and conversations as they are now, in one gzipped tarball.
    /// Claude may still be changing both; `finalBundle` sends the rest.
    nonisolated private static func firstBundle(id: String, root: String, sessions: [Candidate]) throws -> (ProjectSnapshot, [ConversationCopy], Data) {
        try staging("whattheport-out-\(id)") { folder in
            let snapshot = try ProjectSnapshot.take(root: root, id: id, keep: false)
            try snapshot.archive().write(to: folder.appendingPathComponent("project.tar.gz"))
            let conversations = try sessions.map {
                try ConversationCopy.start(session: $0.session.sessionID, transcript: $0.transcript, into: folder.appendingPathComponent("claude"))
            }
            return (snapshot, conversations, try Tar.create(from: folder))
        }
    }

    /// What changed since the first bundle, once Claude has stopped, with the
    /// token. Also returns each transcript's final size.
    nonisolated private static func finalBundle(id: String, root: String, since copied: ProjectSnapshot, conversations: [ConversationCopy],
                                                token: String) throws -> (ProjectSnapshot, [String: Int], Data) {
        try staging("whattheport-out-\(id)") { folder in
            let snapshot = try ProjectSnapshot.take(root: root, id: id)
            do {
                try snapshot.changes(since: copied).write(to: folder.appendingPathComponent("changes.patch"))
                var sizes: [String: Int] = [:]
                for conversation in conversations {
                    sizes[conversation.session] = try conversation.finish(into: folder.appendingPathComponent("claude"))
                }
                let tokenFile = folder.appendingPathComponent("token")
                try Data(token.utf8).write(to: tokenFile)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenFile.path)
                return (snapshot, sizes, try Tar.create(from: folder))
            } catch {
                snapshot.release()
                throw error
            }
        }
    }

    /// Runs `body` with a private temporary folder that's deleted straight after.
    nonisolated private static func staging<T>(_ name: String, _ body: (URL) throws -> T) throws -> T {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try? manager.removeItem(at: folder)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: folder) }
        try manager.createDirectory(at: folder.appendingPathComponent("claude"), withIntermediateDirectories: false)
        return try body(folder)
    }

    // MARK: - Coming back

    /// Brings back everything, or only the hand-overs in `ids`.
    func bringBack(_ ids: Set<String>? = nil) {
        bringBack { ids?.contains($0.id) ?? true }
    }

    /// The lid opened: what left because it closed comes back.
    func lidOpened() {
        leaveNext = nil
        // Opened before macOS stopped waiting, so it never slept.
        if let deadline = sleepsAt, deadline > Date() { sleepsAt = nil }
        bringBack { $0.returnsWithLid }
    }

    private func bringBack(where matches: @escaping (Handover) -> Bool) {
        if work != nil {
            let queued = returnNext
            returnNext = { matches($0) || queued?($0) == true }
            if phase == .leaving, let deadline = sleepsAt, deadline > Date() { sleepsAt = nil }
            return
        }
        let ids = Set(handovers.filter(matches).map(\.id))
        guard !ids.isEmpty else { return }
        phase = .returning
        problem = nil
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Bringing agent sessions back from the cloud")
        work = Task { [weak self] in
            await self?.performReturn(ids)
            ProcessInfo.processInfo.endActivity(activity)
            self?.finishWork()
        }
    }

    /// Whether it's waiting for other work to finish moving before it returns.
    func isWaitingToReturn(_ handover: Handover) -> Bool {
        (handover.state == .inCloud || handover.state == .failed) && returnNext?(handover) == true
    }

    /// Whether the project at `root` is waiting for others to finish moving.
    func isWaitingToMove(_ root: String) -> Bool { moveNext.contains(root) }

    func isMoving(_ root: String) -> Bool {
        phase == .leaving && (movingRoots?.contains(root) ?? true)
    }

    func dismissProblem() { problem = nil }

    /// Starts whatever was asked for meanwhile, then lets macOS sleep once
    /// nothing is on the move.
    private func finishWork() {
        work = nil
        movingRoots = nil
        copyingRoots = []
        let tried = attempted
        attempted = []
        if let nextReason = leaveNext {
            leaveNext = nil
            let queuedManual = moveNext
            moveNext = []
            startHandOver(reason: nextReason, roots: nil, manualRoots: queuedManual, completion: nil)
        }
        if work == nil, let matches = returnNext {
            returnNext = nil
            bringBack { matches($0) && !tried.contains($0.id) }
        }
        if work == nil, !moveNext.isEmpty {
            let roots = moveNext
            moveNext = []
            handOver(reason: .manual, roots: roots)
        }
        guard work == nil else { return }
        sleepsAt = nil
        let idle = pendingStops.filter { !isNeeded($0) }
        pendingStops = []
        if !idle.isEmpty {
            Task { [weak self] in
                guard let self else { return }
                for machine in idle where self.work == nil && !self.isNeeded(machine) {
                    if let provider = try? await self.env.makeProvider(machine.provider) {
                        try? await provider.stop(machine)
                    }
                }
            }
        }
        let done = waiters
        waiters = []
        done.forEach { $0() }
    }

    private func performReturn(_ ids: Set<String>) async {
        await stopping?.value
        stopStates = [:]
        attempted = ids
        var usedMachines: [CloudMachine] = []
        var cameBack = false
        let currentHandovers = handovers.filter { ids.contains($0.id) }
        for handover in currentHandovers {
            // Given up on while an earlier one was coming back.
            guard handovers.contains(where: { $0.id == handover.id }) else { continue }
            let machine = await bringBack(handover)
            if let machine, !usedMachines.contains(machine) { usedMachines.append(machine) }
            if !cameBack, handover.remoteRoot != nil, !handovers.contains(where: { $0.id == handover.id }) {
                env.playCue(.back)
                cameBack = true
            }
        }
        await drainPendingCleanups()
        // Stop billing for every machine that has no remaining active hand-overs.
        for machine in usedMachines where !isNeeded(machine) {
            if let provider = try? await env.makeProvider(machine.provider) {
                try? await provider.stop(machine)
            }
        }
        phase = handovers.isEmpty ? .idle : .inCloud
    }

    /// Brings one hand-over's work back, or marks it failed to try again
    /// later. Returns the machine it reached, if any.
    private func bringBack(_ returning: Handover) async -> CloudMachine? {
        var handover = returning
        guard let machine = handover.machine else {
            // Never assigned a machine: the Mac's copy is still the real one.
            drop(handover, reopen: true)
            return nil
        }
        guard let remoteRoot = handover.remoteRoot else {
            // Crashed during upload/setup before launch: clean remote token/staging and drop.
            var reached: CloudMachine?
            if let provider = try? await env.makeProvider(machine.provider) {
                await runCleanupOrQueue(handoverID: handover.id, machine: machine, sessions: handover.sessions.map(\.id), provider: provider)
                reached = machine
            } else {
                enqueueCleanup(handoverID: handover.id, machine: machine, sessions: handover.sessions.map(\.id))
            }
            giveBack(handover, because: CloudError.interruptedBySleep)
            return reached
        }
        handover.state = .returning
        handover.error = nil
        update(handover)
        var woke: CloudMachine?
        do {
            let provider = try await env.makeProvider(machine.provider)
            // Wi-Fi takes a few seconds to come back after waking. Never spin up a
            // blank sandbox during return (`allowCreate: false`).
            let awake = try await retrying { try await provider.wake(existing: machine, name: "whattheport", allowCreate: false) }
            woke = awake
            let collect = try await provider.run(CloudScripts.collect(handover: handover.id, project: remoteRoot,
                                                                      sessions: handover.sessions.map(\.id)),
                                                 on: awake, timeout: 300)
            guard collect.succeeded else { throw CloudError.commandFailed(String(collect.output.suffix(400))) }
            let archive = try await provider.download(CloudScripts.outArchive(handover.id), from: awake)
            let (outcome, runs) = try await Task.detached { [handover] in try Self.bringHome(handover, archive: archive) }.value
            // Only delete remote transcripts & archive once Mac confirmed apply+merge succeeded.
            await runCleanupOrQueue(handoverID: handover.id, machine: awake, sessions: handover.sessions.map(\.id), provider: provider)
            finish(handover, outcome: outcome, runs: runs)
            return awake
        } catch {
            handover.state = .failed
            handover.error = error.localizedDescription
            update(handover)
            problem = error.localizedDescription
            env.announceReturnFailed(handover.projectName, error.localizedDescription)
            return woke
        }
    }

    /// Opens each conversation again with its first message back (carry on,
    /// or say what it did) and tells the person how it went.
    private func finish(_ handover: Handover, outcome: ProjectSnapshot.Outcome, runs: [String: CloudRun]) {
        handovers.removeAll { $0.id == handover.id }
        save()
        if runs.values.contains(where: { $0.last?.isSignInError == true }) { env.rejectToken() }
        for session in handover.sessions {
            let run = runs[session.id]
            let harness = session.harness ?? .terminal
            let started = run.map { $0.state != .unstarted || $0.addedTurns } ?? false
            let prompt = started ? CloudScripts.returnPrompt(state: run?.state ?? .stopped, outcome: outcome) : CloudScripts.moveFailedPrompt
            // One that never ran there goes back to how it was, whatever the setting.
            let reopens = !started || env.shouldReopen()
            if reopens { env.reopen(session.id, session.directory, harness, prompt) }
            let kind: CloudNote.Kind = !started ? .couldNotMove : run?.last?.isError == true ? .failedInCloud : .returned
            add(CloudNote(sessionID: session.id, project: handover.projectName, title: session.title, directory: session.directory,
                          harness: harness, conductorChat: session.conductorChat, kind: kind,
                          message: started ? run?.last.map { String($0.text.prefix(1200)) } : L10n.text("Claude couldn't start in the cloud."),
                          changes: started ? outcome.summary : nil, shortChanges: started ? outcome.shortSummary : nil,
                          prompt: prompt, reopened: harness == .terminal && reopens))
        }
    }

    /// How one conversation got on in the cloud.
    private struct CloudRun: Sendable {
        let state: CloudScripts.CloudState
        /// It wrote something to the conversation, so it did run.
        let addedTurns: Bool
        let last: TranscriptMerge.LastMessage?
    }

    /// Applies the cloud's diff first, then merges conversations on the Mac.
    nonisolated private static func bringHome(_ handover: Handover, archive: Data) throws -> (ProjectSnapshot.Outcome, [String: CloudRun]) {
        let manager = FileManager.default
        let inbox = manager.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("whattheport-in-\(handover.id)", isDirectory: true)
        try? manager.removeItem(at: inbox)
        try manager.createDirectory(at: inbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: inbox) }
        try Tar.extract(archive, into: inbox)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let stamp = formatter.string(from: handover.startedAt)
        // Apply code changes BEFORE mutating local transcripts so a git apply failure
        // leaves local transcripts clean for a retry.
        let outcome = try handover.snapshot.apply(patch: inbox.appendingPathComponent("changes.patch"), stamp: stamp)

        var runs: [String: CloudRun] = [:]
        for session in handover.sessions where Shell.isSafeSessionID(session.id) {
            let state = (try? String(contentsOf: inbox.appendingPathComponent("claude/\(session.id).state"), encoding: .utf8))
                .flatMap { CloudScripts.CloudState(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? .unstarted
            runs[session.id] = CloudRun(state: state, addedTurns: false, last: nil)
            let cloud = inbox.appendingPathComponent("claude/\(session.id).jsonl")
            guard let data = try? Data(contentsOf: cloud) else { continue }
            let local = URL(fileURLWithPath: session.transcript)
            let turns = TranscriptMerge.newTurns(cloud: data, originalBytes: session.transcriptBytes)
            runs[session.id] = CloudRun(state: state, addedTurns: !turns.isEmpty, last: TranscriptMerge.lastMessage(in: turns))
            try TranscriptMerge.merge(cloud: data, originalBytes: session.transcriptBytes, into: local)
            let folder = inbox.appendingPathComponent("claude/\(session.id)")
            if manager.fileExists(atPath: folder.path) {
                try TranscriptMerge.mergeFolder(from: folder, into: local.deletingPathExtension())
            }
        }
        handover.snapshot.release()
        return (outcome, runs)
    }

    /// Forgets a hand-over that failed for good, wipes its remote OAuth token and
    /// stops the sandbox if unused, and gives its sessions back to the Mac.
    func discard(_ handover: Handover) {
        handover.snapshot.release()
        drop(handover, reopen: true)
        if work == nil { phase = handovers.isEmpty ? .idle : .inCloud }
        if handovers.isEmpty { problem = nil }
        if let machine = handover.machine {
            let handoverID = handover.id
            let sessionIDs = handover.sessions.map(\.id)
            stopStates[machine.id] = nil
            Task { [weak self] in
                guard let self else { return }
                if let provider = try? await self.env.makeProvider(machine.provider) {
                    await self.runCleanupOrQueue(handoverID: handoverID, machine: machine, sessions: sessionIDs, provider: provider)
                    if self.work == nil {
                        if !self.isNeeded(machine) { try? await provider.stop(machine) }
                    } else if !self.pendingStops.contains(machine) {
                        self.pendingStops.append(machine)
                    }
                } else {
                    self.enqueueCleanup(handoverID: handoverID, machine: machine, sessions: sessionIDs)
                }
            }
        }
    }

    private func enqueueCleanup(handoverID: String, machine: CloudMachine, sessions: [String]) {
        guard !pendingCleanups.contains(where: { $0.handoverID == handoverID && $0.machine == machine }) else { return }
        pendingCleanups.append(PendingCleanup(handoverID: handoverID, machine: machine, sessions: sessions))
        save()
    }

    /// Its sessions are running in the cloud now, so no clean-up, this one or
    /// one left from an earlier hand-over, may stop them.
    private func forgetCleanup(handoverID: String, machine: CloudMachine, running: Set<String>) {
        pendingCleanups.removeAll { $0.handoverID == handoverID && $0.machine == machine }
        for index in pendingCleanups.indices where pendingCleanups[index].machine == machine {
            pendingCleanups[index].sessions.removeAll(where: running.contains)
        }
        save()
    }

    @discardableResult
    private func runCleanupOrQueue(handoverID: String, machine: CloudMachine, sessions: [String], provider: CloudProvider) async -> Bool {
        do {
            let result = try await provider.run(CloudScripts.cleanup(handover: handoverID, sessions: sessions), on: machine, timeout: 60)
            if result.succeeded {
                pendingCleanups.removeAll { $0.handoverID == handoverID && $0.machine == machine }
                save()
                return true
            }
        } catch {}
        enqueueCleanup(handoverID: handoverID, machine: machine, sessions: sessions)
        return false
    }

    /// Retries any previously failed remote cleanups so tokens or transcripts
    /// left behind by a network drop are wiped as soon as the sandbox is reachable.
    func drainPendingCleanups(preferring active: (machine: CloudMachine, provider: CloudProvider)? = nil) async {
        let queued = pendingCleanups
        guard !queued.isEmpty else { return }
        var machinesToStop: [CloudMachine] = []
        for item in queued {
            let provider: CloudProvider
            let targetMachine: CloudMachine
            if let active, active.machine == item.machine {
                provider = active.provider
                targetMachine = active.machine
            } else {
                guard let created = try? await env.makeProvider(item.machine.provider) else { continue }
                provider = created
                stopStates[item.machine.id] = nil
                do {
                    targetMachine = try await provider.wake(existing: item.machine, name: "whattheport", allowCreate: false)
                } catch CloudError.http(let status, _) where status == 404 {
                    // Sandbox is gone, so its disk and any token are already gone.
                    pendingCleanups.removeAll { $0 == item }
                    save()
                    continue
                } catch CloudError.unexpectedResponse(let msg) where msg.localizedCaseInsensitiveContains("no longer available") {
                    pendingCleanups.removeAll { $0 == item }
                    save()
                    continue
                } catch {
                    continue
                }
            }
            // A session that went back to the cloud since then is working there now.
            let current = Set(handovers.filter { $0.machine == item.machine }.flatMap(\.sessions).map(\.id))
            if let result = try? await provider.run(CloudScripts.cleanup(handover: item.handoverID, sessions: item.sessions.filter { !current.contains($0) }), on: targetMachine, timeout: 60),
               result.succeeded {
                pendingCleanups.removeAll { $0 == item }
                save()
                if active?.machine != targetMachine && !machinesToStop.contains(targetMachine) {
                    machinesToStop.append(targetMachine)
                }
            }
        }
        for machine in machinesToStop where !isNeeded(machine) {
            if let provider = try? await env.makeProvider(machine.provider) {
                try? await provider.stop(machine)
            }
        }
    }

    private func drop(_ handover: Handover, reopen: Bool) {
        handovers.removeAll { $0.id == handover.id }
        save()
        guard reopen, env.shouldReopen() else { return }
        for session in handover.sessions {
            env.reopen(session.id, session.directory, session.harness ?? .terminal, nil)
        }
    }

    // MARK: - Telling the person

    /// Notes nobody opened go after a day.
    private static let noteLifetime: TimeInterval = 24 * 60 * 60

    private func add(_ note: CloudNote) {
        notes.removeAll { $0.id == note.id || $0.date < Date().addingTimeInterval(-Self.noteLifetime) }
        notes.insert(note, at: 0)
        save()
        env.announceNote(note)
    }

    func open(_ note: CloudNote) {
        note.open()
        dismiss(note)
    }

    func dismiss(_ note: CloudNote) {
        notes.removeAll { $0.id == note.id }
        save()
    }

    func dismissNotes() {
        notes = []
        save()
    }

    /// Terminal sessions open again in a new window, sent `prompt`. Conductor
    /// runs `claude --resume` itself the next time you send the chat a message,
    /// and a second process on the same conversation would lose messages,
    /// so those are left to Conductor; `CloudNote` copies the prompt for them.
    static func reopen(sessionID: String, directory: String, harness: AgentHarness, prompt: String? = nil) {
        guard harness == .terminal else { return }
        SessionLauncher.resume(AgentSession(kind: .claudeCode, id: sessionID, title: nil, transcript: nil, startedAt: nil, directory: directory),
                               fallbackDirectory: directory, prompt: prompt)
    }

    private func retrying<T>(_ attempt: () async throws -> T) async throws -> T {
        var delay = 2.0
        for _ in 0..<5 {
            do {
                return try await attempt()
            } catch {
                let retryable = (error is URLError) || ((error as? CloudError)?.isTransient == true)
                guard retryable else { throw error }
                await env.retryDelay(delay)
                delay = min(delay * 2, 20)
            }
        }
        return try await attempt()
    }

    /// Snapshot mode only: projects working in Vercel Sandbox, never saved.
    func showSnapshotPreview() {
        let snapshot = ProjectSnapshot(root: "/Users/you/code/storefront", branch: "checkout-redesign", commit: "", tree: "", ref: "")
        let session = Handover.Session(id: "preview", title: "Redesign checkout", directory: snapshot.root, subpath: "",
                                       transcript: "", transcriptBytes: 0, handle: nil, harness: .conductor)
        let second = Handover.Session(id: "preview-2", title: "Fix tax rounding", directory: snapshot.root, subpath: "",
                                      transcript: "", transcriptBytes: 0, handle: nil, harness: .terminal)
        handovers = [Handover(id: "preview", startedAt: Date().addingTimeInterval(-720), machine: CloudMachine(provider: .vercel, id: "preview"),
                              snapshot: snapshot, remoteRoot: snapshot.root, sessions: [session, second], state: .inCloud, error: nil)]
        phase = .inCloud
        var done = Handover.Session(id: "preview-3", title: "Write API tests", directory: "/Users/you/code/api", subpath: "",
                                    transcript: "", transcriptBytes: 0, handle: nil, harness: .terminal)
        done.ending = .finished
        handovers.append(Handover(id: "preview-done", startedAt: Date().addingTimeInterval(-2400), machine: CloudMachine(provider: .vercel, id: "preview"),
                                  snapshot: ProjectSnapshot(root: "/Users/you/code/api", branch: "main", commit: "", tree: "", ref: ""),
                                  remoteRoot: "/Users/you/code/api", sessions: [done], state: .inCloud, error: nil, byHand: true))
    }

    /// Snapshot mode only: one of each kind of note, plus `extra`, never saved.
    func showNotePreview(extra: Int = 0) {
        handovers = []
        phase = .idle
        func note(_ id: String, _ project: String, _ title: String, _ harness: AgentHarness, _ kind: CloudNote.Kind, _ message: String, _ outcome: ProjectSnapshot.Outcome?) -> CloudNote {
            CloudNote(sessionID: id, project: project, title: title, directory: "/Users/you/code/\(project)", harness: harness, conductorChat: nil,
                      kind: kind, message: message, changes: outcome?.summary, shortChanges: outcome?.shortSummary, prompt: "", reopened: harness == .terminal)
        }
        notes = [
            note("1", "storefront", "Redesign checkout", .conductor, .returned,
                 "The new checkout is in place and all 42 tests pass. The order summary now stays on screen as you scroll, and the address form checks postcodes as you type.",
                 .applied(files: 6)),
            note("2", "api", "Fix tax rounding", .terminal, .returned, "Rounding now happens once, on the order total.",
                 .applied(files: 2)),
            note("3", "docs", "Rewrite the quick start", .conductor, .couldNotMove, CloudError.interruptedBySleep.localizedDescription, nil),
        ]
        notes += (0..<extra).map { note("extra-\($0)", "admin", "Add filters", .conductor, .returned, "Added the filters.", .unchanged) }
    }

    // MARK: - State

    private func fail(_ error: Error) {
        step = nil
        problem = error.localizedDescription
        phase = handovers.isEmpty ? .idle : .inCloud
    }

    private func update(_ handover: Handover) {
        if let index = handovers.firstIndex(where: { $0.id == handover.id }) { handovers[index] = handover }
        save()
    }

    private func save() {
        let state = SavedState(machines: machines, handovers: handovers, pendingCleanups: pendingCleanups, notes: notes)
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: env.stateURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: env.stateURL.path)
    }
}

/// `tar` from macOS, for the hand-over bundles.
enum Tar {
    static let maxArchiveBytes = CloudHTTP.maxDownloadBytes

    static func create(from directory: URL) throws -> Data {
        let result = run(["-czf", "-", "-C", directory.path, "."], input: nil)
        guard result.status == 0 else { throw CloudError.gitFailed("tar: \(result.error)") }
        return result.data
    }

    static func extract(_ archive: Data, into directory: URL) throws {
        guard archive.count <= maxArchiveBytes else { throw CloudError.tooLarge(archive.count / 1_048_576) }
        let result = run(["-xzf", "-", "-C", directory.path], input: archive)
        guard result.status == 0 else { throw CloudError.gitFailed("tar: \(result.error)") }
    }

    private static func run(_ arguments: [String], input: Data?) -> (status: Int32, data: Data, error: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = arguments
        // macOS tar would otherwise add AppleDouble ._ files for extended attributes.
        process.environment = ["COPYFILE_DISABLE": "1"]
        let output = Pipe(), error = Pipe(), stdin = Pipe()
        process.standardOutput = output
        process.standardError = error
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        do { try process.run() } catch { return (-1, Data(), error.localizedDescription) }
        try? output.fileHandleForWriting.close()
        try? error.fileHandleForWriting.close()
        if let input {
            // Prevent SIGPIPE from killing the whole app if tar exits early on a corrupt archive.
            _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            try? stdin.fileHandleForReading.close()
            DispatchQueue.global(qos: .utility).async {
                try? stdin.fileHandleForWriting.write(contentsOf: input)
                try? stdin.fileHandleForWriting.close()
            }
        }
        final class ErrBox: @unchecked Sendable {
            let lock = NSLock()
            var data = Data()
        }
        let errBox = ErrBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = (try? error.fileHandleForReading.readToEnd()) ?? Data()
            try? error.fileHandleForReading.close()
            errBox.lock.withLock { errBox.data = data }
            group.leave()
        }
        let data = (try? output.fileHandleForReading.readToEnd()) ?? Data()
        try? output.fileHandleForReading.close()
        group.wait()
        process.waitUntilExit()
        return (process.terminationStatus, data, String(decoding: errBox.lock.withLock { errBox.data }, as: UTF8.self))
    }
}
