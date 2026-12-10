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

    var projectName: String { (snapshot.root as NSString).lastPathComponent }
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
    var hasClaudeToken: () -> Bool
    var candidates: () -> [LiveClaudeSession]
    var transcriptFor: (String, String) -> URL?
    var terminateLocal: ([pid_t]) async -> Void
    var reopen: (String, String, AgentHarness) -> Void
    var playCue: (CloudCue.Kind) -> Void
    var recordUsage: () -> Void
    var announceHandover: (Int, String) -> Void
    var announceBlocked: (String) -> Void
    var announceReturn: (String, ProjectSnapshot.Outcome, Bool) -> Void
    var retryDelay: (Double) async -> Void
    var shouldReopen: () -> Bool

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
            claudeToken: { CloudKeychain.read(.claude) },
            hasClaudeToken: { CloudKeychain.has(.claude) },
            candidates: { LiveAgentSessions.claude().filter { $0.harness.canMove && $0.busy } },
            transcriptFor: { ClaudeTranscripts.transcript(for: $0, directory: $1) },
            terminateLocal: { pids in await CloudHandoverCenter.interrupt(pids) },
            reopen: { id, directory, harness in CloudHandoverCenter.reopen(sessionID: id, directory: directory, harness: harness) },
            playCue: { CloudCue.play($0) },
            recordUsage: { Usage.record(.cloudHandover) },
            announceHandover: { AlertCenter.shared.announceHandover(count: $0, provider: $1) },
            announceBlocked: { AlertCenter.shared.announceHandoverBlocked($0) },
            announceReturn: { AlertCenter.shared.announceReturn(project: $0, outcome: $1, inConductor: $2) },
            retryDelay: { await cloudPause($0) },
            shouldReopen: { UserDefaults.standard.bool(forKey: Preferences.cloudReopen) }
        )
    }
}

/// Moves busy Claude Code sessions, in a terminal or in Conductor, to a cloud
/// computer when the lid closes and brings them back when it opens. Off until someone turns it on in
/// Settings → Cloud, adds a provider key and a Claude Code token.
@MainActor
final class CloudHandoverCenter: ObservableObject {
    static let shared = CloudHandoverCenter()

    enum Phase: Equatable { case idle, leaving, inCloud, returning }

    @Published private(set) var handovers: [Handover] = []
    @Published private(set) var phase: Phase = .idle

    /// What a hand-over is doing right now, for the popover's Cloud strip.
    enum Step: Equatable {
        case starting
        case copying(project: String)
        case launching
    }

    @Published private(set) var step: Step?
    /// The last thing that went wrong, shown in Settings and the popover.
    @Published private(set) var problem: String?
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
    /// The lid opened while work was still leaving: bring it back after.
    private var returnWhenDone = false

    /// Whether work is on its way to or from the cloud right now.
    var isMovingWork: Bool { work != nil }

    /// Whether relaunching now would cut a hand-over short: work is on the move,
    /// or running in the cloud, which launching brings back (`applySettings`).
    /// One that failed to come back doesn't count, since launching retries it.
    var isHandingOver: Bool { isMovingWork || handovers.contains { $0.state != .failed } }

    struct PendingCleanup: Codable, Equatable {
        let handoverID: String
        let machine: CloudMachine
        let sessions: [String]
    }

    private struct SavedState: Codable {
        var machines: [String: CloudMachine]
        var handovers: [Handover]
        var pendingCleanups: [PendingCleanup]

        init(machines: [String: CloudMachine], handovers: [Handover], pendingCleanups: [PendingCleanup] = []) {
            self.machines = machines
            self.handovers = handovers
            self.pendingCleanups = pendingCleanups
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            machines = try container.decode([String: CloudMachine].self, forKey: .machines)
            handovers = try container.decode([Handover].self, forKey: .handovers)
            pendingCleanups = (try? container.decodeIfPresent([PendingCleanup].self, forKey: .pendingCleanups)) ?? []
        }
    }

    init(environment: CloudEnvironment? = nil, observeLid: Bool = true) {
        self.env = environment ?? .live
        if let data = try? Data(contentsOf: env.stateURL), let saved = try? JSONDecoder().decode(SavedState.self, from: data) {
            machines = saved.machines
            pendingCleanups = saved.pendingCleanups
            // Any handover stuck in `.returning` from a prior crash must be
            // reset to `.inCloud` so relaunch recovery and UI controls never wedge.
            var recovered = false
            handovers = saved.handovers.map { item in
                guard item.state == .returning else { return item }
                recovered = true
                var copy = item
                copy.state = .inCloud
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
                self.bringBack()
            }
        }
    }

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
        // Work left in the cloud by a crash or a quit comes back at launch.
        if launching, !handovers.isEmpty, work == nil {
            bringBack()
        } else if launching, !pendingCleanups.isEmpty, work == nil {
            Task { [weak self] in await self?.drainPendingCleanups() }
        }
    }

    var hasAngleSensor: Bool { lid.hasAngleSensor }

    /// What's missing before a hand-over can run, or nil when ready.
    static func missingSetup() -> String? {
        let kind = providerKind
        do { _ = try kind.provider(credentials: .load()) } catch { return error.localizedDescription }
        if !CloudKeychain.has(.claude) { return L10n.text("Add a Claude Code token in Settings → Cloud.") }
        return nil
    }

    /// Claude Code sessions in a terminal or Conductor that are working right now.
    static func candidates() -> [LiveClaudeSession] {
        LiveAgentSessions.claude().filter { $0.harness.canMove && $0.busy }
    }

    // MARK: - Going

    enum Reason { case lidClosing, sleeping, manual }

    func handOver(reason: Reason, completion: (() -> Void)? = nil) {
        if work != nil {
            if phase == .leaving {
                // Clear returnWhenDone whenever the lid closes again or sleeps,
                // avoiding a bounce race after a brief reopen.
                if reason == .sleeping || reason == .lidClosing { returnWhenDone = false }
                if let completion { waiters.append(completion) }
                return
            }
            if phase == .returning, reason == .sleeping {
                // Hold off sleep until an in-progress return finishes applying patches.
                if let completion { waiters.append(completion) }
                return
            }
            completion?()
            return
        }
        guard env.isEnabled(), phase == .idle else { completion?(); return }
        let sessions = env.candidates()
        guard !sessions.isEmpty else { completion?(); return }
        if !env.hasClaudeToken() {
            let missing = CloudError.missingClaudeToken.localizedDescription
            problem = missing
            if reason != .manual { env.announceBlocked(missing) }
            completion?()
            return
        }
        phase = .leaving
        problem = nil
        // macOS lets the app run while it holds this, then sleeps once it's released.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Moving agent sessions to the cloud")
        if let completion { waiters.append(completion) }
        returnWhenDone = false
        work = Task { [weak self] in
            await self?.performHandOver(sessions, reason: reason)
            ProcessInfo.processInfo.endActivity(activity)
            self?.finishWork()
        }
    }

    private func performHandOver(_ live: [LiveClaudeSession], reason: Reason) async {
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
        var groups: [String: [LiveClaudeSession]] = [:]
        for session in live {
            guard let root = try? ProjectSnapshot.root(of: session.directory) else { continue }
            groups[root, default: []].append(session)
        }
        guard !groups.isEmpty else {
            problem = L10n.text("Only Claude Code sessions in a Git repository can move to the cloud.")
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
            return
        }

        var started: [Handover] = []
        for (root, sessions) in groups {
            let id = String(UUID().uuidString.prefix(8)).lowercased()
            let resolvedRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
            // Validate transcripts before touching local Claude so sessions we
            // can't move are never interrupted.
            let matched: [(session: LiveClaudeSession, transcript: URL, subpath: String)] = sessions.compactMap { session in
                guard Shell.isSafeSessionID(session.sessionID),
                      let transcript = env.transcriptFor(session.sessionID, session.directory) else { return nil }
                let resolvedDir = URL(fileURLWithPath: session.directory).resolvingSymlinksInPath().path
                let subpath: String
                if resolvedDir == resolvedRoot {
                    subpath = ""
                } else if resolvedDir.hasPrefix(resolvedRoot + "/") {
                    subpath = String(resolvedDir.dropFirst(resolvedRoot.count + 1))
                } else {
                    subpath = ""
                }
                return (session, transcript, subpath)
            }
            guard !matched.isEmpty else { continue }

            // Stop this repo's local Claude copies cleanly before snapshotting so
            // transcripts and working files are quiescent (avoiding SIGSTOP job-control
            // suspension in shells and frozen processes on crash).
            await env.terminateLocal(matched.map(\.session.pid))

            var uploadedToRemote = false
            let movedIDs = matched.map(\.session.sessionID)
            do {
                let snapshot = try await Task.detached { try ProjectSnapshot.take(root: root, id: id) }.value
                let moved: [Handover.Session] = matched.map { item in
                    let bytes = (try? FileManager.default.attributesOfItem(atPath: item.transcript.path)[.size] as? Int) ?? 0
                    return Handover.Session(id: item.session.sessionID, title: item.session.name, directory: item.session.directory,
                                            subpath: item.subpath, transcript: item.transcript.path, transcriptBytes: bytes,
                                            handle: nil, harness: item.session.harness)
                }
                // Persist `machine` BEFORE upload so a crash mid-handover can still
                // clean up the remote sandbox and token on relaunch.
                var handover = Handover(id: id, startedAt: Date(), machine: machine, snapshot: snapshot, remoteRoot: nil,
                                        sessions: moved, state: .leaving, error: nil)
                handovers.append(handover)
                save()
                let pending = handover
                step = .copying(project: (root as NSString).lastPathComponent)
                let bundle = try await Task.detached { try Self.bundle(for: pending, token: token) }.value
                uploadedToRemote = true
                try await provider.upload(archive: bundle, into: CloudScripts.inbox(id), on: machine)
                let setup = try await provider.run(CloudScripts.setup(handover: id, root: root, branch: snapshot.branch,
                                                                      sessions: moved.map { ($0.id, $0.subpath) }),
                                                   on: machine, timeout: 300)
                guard setup.succeeded, let remoteRoot = setup.stdout.split(separator: "\n").last.map(String.init), remoteRoot.hasPrefix("/") else {
                    throw CloudError.commandFailed(String(setup.output.suffix(400)))
                }
                handover.remoteRoot = remoteRoot
                update(handover)
                step = .launching
                for index in handover.sessions.indices {
                    let session = handover.sessions[index]
                    let directory = session.subpath.isEmpty ? remoteRoot : remoteRoot + "/" + session.subpath
                    handover.sessions[index].handle = try await provider.start(CloudScripts.run(handover: id, session: session.id, directory: directory), on: machine)
                }
                handover.state = .inCloud
                update(handover)
                started.append(handover)
            } catch {
                // Clean up any remote token/processes/files from this failed attempt,
                // or queue it for retry if the sandbox is unreachable right now.
                if uploadedToRemote {
                    await runCleanupOrQueue(handoverID: id, machine: machine, sessions: movedIDs, provider: provider)
                }
                let failed = handovers.first { $0.id == id }
                failed?.snapshot.release()
                handovers.removeAll { $0.id == id }
                save()
                // Claude isn't running in the cloud for this project: give its sessions back.
                for item in matched {
                    env.reopen(item.session.sessionID, item.session.directory, item.session.harness)
                }
                problem = error.localizedDescription
            }
        }
        await drainPendingCleanups(preferring: (machine, provider))
        // If nothing successfully started on this machine, stop it immediately so billing stops.
        if started.isEmpty && !handovers.contains(where: { $0.machine == machine }) {
            try? await provider.stop(machine)
        }
        step = nil
        phase = handovers.isEmpty ? .idle : .inCloud
        if !started.isEmpty {
            env.announceHandover(started.flatMap(\.sessions).count, kind.name)
        }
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

    /// Project, conversations and token in one gzipped tarball, built in a
    /// private temporary folder that's deleted straight after.
    nonisolated private static func bundle(for handover: Handover, token: String) throws -> Data {
        let manager = FileManager.default
        let staging = manager.temporaryDirectory.appendingPathComponent("whattheport-out-\(handover.id)", isDirectory: true)
        try? manager.removeItem(at: staging)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.createDirectory(at: staging.appendingPathComponent("claude"), withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: staging) }
        try handover.snapshot.archive().write(to: staging.appendingPathComponent("project.tar.gz"))
        for session in handover.sessions {
            guard Shell.isSafeSessionID(session.id) else { continue }
            let transcript = URL(fileURLWithPath: session.transcript)
            try manager.copyItem(at: transcript, to: staging.appendingPathComponent("claude/\(session.id).jsonl"))
            let folder = transcript.deletingPathExtension()
            if manager.fileExists(atPath: folder.path) {
                try manager.copyItem(at: folder, to: staging.appendingPathComponent("claude/\(session.id)"))
            }
        }
        let tokenFile = staging.appendingPathComponent("token")
        try Data(token.utf8).write(to: tokenFile)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenFile.path)
        return try Tar.create(from: staging)
    }

    // MARK: - Coming back

    func bringBack() {
        if work != nil {
            if phase == .leaving { returnWhenDone = true }
            return
        }
        guard !handovers.isEmpty else { return }
        phase = .returning
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Bringing agent sessions back from the cloud")
        work = Task { [weak self] in
            await self?.performReturn()
            ProcessInfo.processInfo.endActivity(activity)
            self?.finishWork()
        }
    }

    private func finishWork() {
        work = nil
        let done = waiters
        waiters = []
        done.forEach { $0() }
        if returnWhenDone {
            returnWhenDone = false
            bringBack()
        }
    }

    private func performReturn() async {
        var usedMachines: [CloudMachine] = []
        var cameBack = false
        let currentHandovers = handovers
        for var handover in currentHandovers {
            guard let machine = handover.machine else {
                // Never assigned a machine: the Mac's copy is still the real one.
                drop(handover, reopen: true)
                continue
            }
            guard let remoteRoot = handover.remoteRoot else {
                // Crashed during upload/setup before launch: clean remote token/staging and drop.
                if let provider = try? await env.makeProvider(machine.provider) {
                    await runCleanupOrQueue(handoverID: handover.id, machine: machine, sessions: handover.sessions.map(\.id), provider: provider)
                    if !usedMachines.contains(machine) { usedMachines.append(machine) }
                } else {
                    enqueueCleanup(handoverID: handover.id, machine: machine, sessions: handover.sessions.map(\.id))
                }
                handover.snapshot.release()
                drop(handover, reopen: true)
                continue
            }
            handover.state = .returning
            update(handover)
            do {
                let provider = try await env.makeProvider(machine.provider)
                // Wi-Fi takes a few seconds to come back after waking. Never spin up a
                // blank sandbox during return (`allowCreate: false`).
                let awake = try await retrying { try await provider.wake(existing: machine, name: "whattheport", allowCreate: false) }
                let collect = try await provider.run(CloudScripts.collect(handover: handover.id, project: remoteRoot,
                                                                          sessions: handover.sessions.map(\.id)),
                                                     on: awake, timeout: 300)
                guard collect.succeeded else { throw CloudError.commandFailed(String(collect.output.suffix(400))) }
                let archive = try await provider.download(CloudScripts.outArchive(handover.id), from: awake)
                let outcome = try await Task.detached { [handover] in try Self.bringHome(handover, archive: archive) }.value
                // Only delete remote transcripts & archive once Mac confirmed apply+merge succeeded.
                await runCleanupOrQueue(handoverID: handover.id, machine: awake, sessions: handover.sessions.map(\.id), provider: provider)
                if !usedMachines.contains(awake) { usedMachines.append(awake) }
                drop(handover, reopen: true)
                if !cameBack { env.playCue(.back) }
                cameBack = true
                env.announceReturn(handover.projectName, outcome,
                                   handover.sessions.contains { $0.harness == .conductor })
            } catch {
                handover.state = .failed
                handover.error = error.localizedDescription
                update(handover)
                problem = error.localizedDescription
            }
        }
        await drainPendingCleanups()
        // Stop billing for every machine that has no remaining active hand-overs.
        for machine in usedMachines where !handovers.contains(where: { $0.machine == machine }) {
            if let provider = try? await env.makeProvider(machine.provider) {
                try? await provider.stop(machine)
            }
        }
        phase = handovers.isEmpty ? .idle : .inCloud
    }

    /// Applies the cloud's diff first, then merges conversations on the Mac.
    nonisolated private static func bringHome(_ handover: Handover, archive: Data) throws -> ProjectSnapshot.Outcome {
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

        for session in handover.sessions where Shell.isSafeSessionID(session.id) {
            let cloud = inbox.appendingPathComponent("claude/\(session.id).jsonl")
            guard let data = try? Data(contentsOf: cloud) else { continue }
            let local = URL(fileURLWithPath: session.transcript)
            try TranscriptMerge.merge(cloud: data, originalBytes: session.transcriptBytes, into: local)
            let folder = inbox.appendingPathComponent("claude/\(session.id)")
            if manager.fileExists(atPath: folder.path) {
                try TranscriptMerge.mergeFolder(from: folder, into: local.deletingPathExtension())
            }
        }
        handover.snapshot.release()
        return outcome
    }

    /// Forgets a hand-over that failed for good, wipes its remote OAuth token and
    /// stops the sandbox if unused, and gives its sessions back to the Mac.
    func discard(_ handover: Handover) {
        handover.snapshot.release()
        drop(handover, reopen: true)
        phase = handovers.isEmpty ? .idle : .inCloud
        if let machine = handover.machine {
            let handoverID = handover.id
            let sessionIDs = handover.sessions.map(\.id)
            Task { [weak self] in
                guard let self else { return }
                if let provider = try? await self.env.makeProvider(machine.provider) {
                    await self.runCleanupOrQueue(handoverID: handoverID, machine: machine, sessions: sessionIDs, provider: provider)
                    if !self.handovers.contains(where: { $0.machine == machine }) {
                        try? await provider.stop(machine)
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
            if let result = try? await provider.run(CloudScripts.cleanup(handover: item.handoverID, sessions: item.sessions), on: targetMachine, timeout: 60),
               result.succeeded {
                pendingCleanups.removeAll { $0 == item }
                save()
                if active?.machine != targetMachine && !machinesToStop.contains(targetMachine) {
                    machinesToStop.append(targetMachine)
                }
            }
        }
        for machine in machinesToStop where !handovers.contains(where: { $0.machine == machine }) {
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
            env.reopen(session.id, session.directory, session.harness ?? .terminal)
        }
    }

    /// Terminal sessions open again in a new window. Conductor runs
    /// `claude --resume` itself the next time you send the chat a message,
    /// and a second process on the same conversation would lose messages,
    /// so those are left to Conductor.
    static func reopen(sessionID: String, directory: String, harness: AgentHarness) {
        guard harness == .terminal else { return }
        SessionLauncher.resume(AgentSession(kind: .claudeCode, id: sessionID, title: nil, transcript: nil, startedAt: nil, directory: directory),
                               fallbackDirectory: directory)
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

    /// Snapshot mode only: one project working in boat, never saved.
    func showSnapshotPreview() {
        let snapshot = ProjectSnapshot(root: "/Users/you/code/storefront", branch: "checkout-redesign", commit: "", tree: "", ref: "")
        let session = Handover.Session(id: "preview", title: "Redesign checkout", directory: snapshot.root, subpath: "",
                                       transcript: "", transcriptBytes: 0, handle: nil, harness: .conductor)
        let second = Handover.Session(id: "preview-2", title: "Fix tax rounding", directory: snapshot.root, subpath: "",
                                      transcript: "", transcriptBytes: 0, handle: nil, harness: .terminal)
        handovers = [Handover(id: "preview", startedAt: Date(), machine: CloudMachine(provider: .vercel, id: "preview"),
                              snapshot: snapshot, remoteRoot: snapshot.root, sessions: [session, second], state: .inCloud, error: nil)]
        phase = .inCloud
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
        let state = SavedState(machines: machines, handovers: handovers, pendingCleanups: pendingCleanups)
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
