import AppKit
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

    private let lid = LidMonitor()
    private var machines: [String: CloudMachine] = [:]
    private var work: Task<Void, Never>?
    /// Called when the current hand-over or return finishes, such as macOS
    /// waiting to sleep.
    private var waiters: [() -> Void] = []
    /// The lid opened while work was still leaving: bring it back after.
    private var returnWhenDone = false

    private struct SavedState: Codable {
        var machines: [String: CloudMachine]
        var handovers: [Handover]
    }

    private static var stateURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WhatThePort", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent("cloud-handovers.json")
    }

    private init() {
        if let data = try? Data(contentsOf: Self.stateURL), let saved = try? JSONDecoder().decode(SavedState.self, from: data) {
            machines = saved.machines
            handovers = saved.handovers
        }
        phase = handovers.contains { $0.state == .inCloud || $0.state == .leaving } ? .inCloud : .idle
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

    // MARK: - Settings

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: Preferences.cloudEnabled) }
    static var providerKind: CloudProviderKind {
        CloudProviderKind(rawValue: UserDefaults.standard.string(forKey: Preferences.cloudProvider) ?? "") ?? .vercel
    }

    /// Starts or stops watching the lid to match Settings. Work already in
    /// the cloud still comes back when it's turned off.
    func applySettings(launching: Bool = false) {
        if Self.isEnabled || !handovers.isEmpty {
            lid.start(useAngle: Self.isEnabled && UserDefaults.standard.bool(forKey: Preferences.cloudLidAngle))
        } else {
            lid.stop()
        }
        // Work left in the cloud by a crash or a quit comes back at launch.
        if launching, !handovers.isEmpty, work == nil { bringBack() }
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
        if work != nil, phase == .leaving {
            // The lid angle already started it; sleep waits for it to finish.
            if reason == .sleeping { returnWhenDone = false }
            if let completion { waiters.append(completion) }
            return
        }
        guard Self.isEnabled, work == nil, phase == .idle else { completion?(); return }
        let sessions = Self.candidates()
        guard !sessions.isEmpty else { completion?(); return }
        if let missing = Self.missingSetup() {
            problem = missing
            // The lid is closing, so Settings isn't on screen: say why nothing moved.
            if reason != .manual { AlertCenter.shared.announceHandoverBlocked(missing) }
            completion?()
            return
        }
        phase = .leaving
        problem = nil
        CloudCue.play(.leaving)
        // macOS lets the app run while it holds this, then sleeps once it's released.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Moving agent sessions to the cloud")
        if let completion { waiters.append(completion) }
        returnWhenDone = false
        work = Task { [weak self] in
            await self?.performHandOver(sessions)
            ProcessInfo.processInfo.endActivity(activity)
            self?.finishWork()
        }
        Usage.record(.cloudHandover)
    }

    private func performHandOver(_ live: [LiveClaudeSession]) async {
        let kind = Self.providerKind
        let provider: CloudProvider
        let token: String
        do {
            provider = try kind.provider(credentials: .load())
            guard let claude = CloudKeychain.read(.claude) else { throw CloudError.missingCredentials(kind) }
            token = claude
        } catch {
            fail(error)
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

        // Nothing on the Mac stops until the cloud computer answers, so a
        // wrong key or no network leaves every session where it was.
        let machine: CloudMachine
        step = .starting
        do {
            machine = try await provider.wake(existing: machines[kind.rawValue], name: "whattheport")
            machines[kind.rawValue] = machine
            save()
        } catch {
            fail(error)
            return
        }

        // Stop the Mac's copies first, so each conversation is final and the
        // Mac can't append to it when it wakes.
        await Self.interrupt(groups.values.flatMap { $0 }.map(\.pid))

        var started: [Handover] = []
        for (root, sessions) in groups {
            let id = String(UUID().uuidString.prefix(8)).lowercased()
            do {
                let snapshot = try await Task.detached { try ProjectSnapshot.take(root: root, id: id) }.value
                let moved: [Handover.Session] = sessions.compactMap { session in
                    guard let transcript = ClaudeTranscripts.transcript(for: session.sessionID, directory: session.directory) else { return nil }
                    let bytes = (try? FileManager.default.attributesOfItem(atPath: transcript.path)[.size] as? Int) ?? 0
                    let subpath = session.directory.hasPrefix(root) ? String(session.directory.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")) : ""
                    return Handover.Session(id: session.sessionID, title: session.name, directory: session.directory, subpath: subpath,
                                            transcript: transcript.path, transcriptBytes: bytes, handle: nil, harness: session.harness)
                }
                // A session whose transcript can't be found stays on the Mac.
                for session in sessions where !moved.contains(where: { $0.id == session.sessionID }) {
                    Self.reopen(sessionID: session.sessionID, directory: session.directory, harness: session.harness)
                }
                guard !moved.isEmpty else {
                    snapshot.release()
                    continue
                }
                var handover = Handover(id: id, startedAt: Date(), machine: nil, snapshot: snapshot, remoteRoot: nil,
                                        sessions: moved, state: .leaving, error: nil)
                handovers.append(handover)
                save()
                let pending = handover
                step = .copying(project: (root as NSString).lastPathComponent)
                let bundle = try await Task.detached { try Self.bundle(for: pending, token: token) }.value
                handover.machine = machine
                try await provider.upload(archive: bundle, into: CloudScripts.inbox(id), on: machine)
                let setup = try await provider.run(CloudScripts.setup(handover: id, root: root, branch: snapshot.branch,
                                                                      sessions: moved.map { ($0.id, $0.subpath) }),
                                                   on: machine, timeout: 300)
                guard setup.succeeded, let remoteRoot = setup.stdout.split(separator: "\n").last.map(String.init), remoteRoot.hasPrefix("/") else {
                    throw CloudError.commandFailed(String(setup.output.suffix(400)))
                }
                handover.remoteRoot = remoteRoot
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
                // Claude isn't running in the cloud for this project: give the sessions back now.
                let failed = handovers.first { $0.id == id }
                failed?.snapshot.release()
                handovers.removeAll { $0.id == id }
                save()
                let moved = Set(failed?.sessions.map(\.id) ?? sessions.map(\.sessionID))
                for session in sessions where moved.contains(session.sessionID) {
                    Self.reopen(sessionID: session.sessionID, directory: session.directory, harness: session.harness)
                }
                problem = error.localizedDescription
            }
        }
        step = nil
        phase = handovers.isEmpty ? .idle : .inCloud
        if !started.isEmpty {
            AlertCenter.shared.announceHandover(count: started.flatMap(\.sessions).count, provider: kind.name)
        }
    }

    /// Asks each Claude Code to stop like Ctrl-C would, then makes sure.
    private static func interrupt(_ pids: [pid_t]) async {
        for pid in pids { kill(pid, SIGINT) }
        for _ in 0..<8 where pids.contains(where: { kill($0, 0) == 0 }) { await cloudPause(0.25) }
        for pid in pids where kill(pid, 0) == 0 { kill(pid, SIGTERM) }
        for _ in 0..<4 where pids.contains(where: { kill($0, 0) == 0 }) { await cloudPause(0.25) }
        for pid in pids where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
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
        guard handovers.contains(where: { $0.state != .returning }) else { return }
        phase = .returning
        work = Task { [weak self] in
            await self?.performReturn()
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
        let credentials = CloudCredentials.load()
        var usedMachines: [CloudMachine] = []
        var cameBack = false
        for var handover in handovers {
            guard let machine = handover.machine, let remoteRoot = handover.remoteRoot else {
                // It never reached the cloud: the Mac's copy is still the real one.
                drop(handover, reopen: true)
                continue
            }
            handover.state = .returning
            update(handover)
            do {
                let provider = try machine.provider.provider(credentials: credentials)
                // Wi-Fi takes a few seconds to come back after waking.
                let awake = try await Self.retrying { try await provider.wake(existing: machine, name: "whattheport") }
                let collect = try await provider.run(CloudScripts.collect(handover: handover.id, project: remoteRoot,
                                                                          sessions: handover.sessions.map(\.id)),
                                                     on: awake, timeout: 300)
                guard collect.succeeded else { throw CloudError.commandFailed(String(collect.output.suffix(400))) }
                let archive = try await provider.download(CloudScripts.outArchive(handover.id), from: awake)
                let outcome = try await Task.detached { [handover] in try Self.bringHome(handover, archive: archive) }.value
                if !usedMachines.contains(awake) { usedMachines.append(awake) }
                drop(handover, reopen: true)
                if !cameBack { CloudCue.play(.back) }
                cameBack = true
                AlertCenter.shared.announceReturn(project: handover.projectName, outcome: outcome,
                                                  inConductor: handover.sessions.contains { $0.harness == .conductor })
            } catch {
                handover.state = .failed
                handover.error = error.localizedDescription
                update(handover)
                problem = error.localizedDescription
            }
        }
        // Stop billing. Failed hand-overs keep their machine's disk for a retry.
        for machine in usedMachines where !handovers.contains(where: { $0.machine == machine }) {
            if let provider = try? machine.provider.provider(credentials: credentials) {
                try? await provider.stop(machine)
            }
        }
        phase = handovers.isEmpty ? .idle : .inCloud
    }

    /// Applies the cloud's diff and conversations on the Mac.
    nonisolated private static func bringHome(_ handover: Handover, archive: Data) throws -> ProjectSnapshot.Outcome {
        let manager = FileManager.default
        let inbox = manager.temporaryDirectory.appendingPathComponent("whattheport-in-\(handover.id)", isDirectory: true)
        try? manager.removeItem(at: inbox)
        try manager.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: inbox) }
        try Tar.extract(archive, into: inbox)

        for session in handover.sessions {
            let cloud = inbox.appendingPathComponent("claude/\(session.id).jsonl")
            guard let data = try? Data(contentsOf: cloud) else { continue }
            let local = URL(fileURLWithPath: session.transcript)
            try TranscriptMerge.merge(cloud: data, originalBytes: session.transcriptBytes, into: local)
            let folder = inbox.appendingPathComponent("claude/\(session.id)")
            if manager.fileExists(atPath: folder.path) {
                try TranscriptMerge.mergeFolder(from: folder, into: local.deletingPathExtension())
            }
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let stamp = formatter.string(from: handover.startedAt)
        let outcome = try handover.snapshot.apply(patch: inbox.appendingPathComponent("changes.patch"), stamp: stamp)
        handover.snapshot.release()
        return outcome
    }

    /// Forgets a hand-over that failed for good, and gives its sessions back
    /// to the Mac as they were when they left.
    func discard(_ handover: Handover) {
        handover.snapshot.release()
        drop(handover, reopen: true)
        phase = handovers.isEmpty ? .idle : .inCloud
    }

    private func drop(_ handover: Handover, reopen: Bool) {
        handovers.removeAll { $0.id == handover.id }
        save()
        guard reopen, UserDefaults.standard.bool(forKey: Preferences.cloudReopen) else { return }
        for session in handover.sessions {
            Self.reopen(sessionID: session.id, directory: session.directory, harness: session.harness ?? .terminal)
        }
    }

    /// Terminal sessions open again in a new window. Conductor runs
    /// `claude --resume` itself the next time you send the chat a message,
    /// and a second process on the same conversation would lose messages,
    /// so those are left to Conductor.
    private static func reopen(sessionID: String, directory: String, harness: AgentHarness) {
        guard harness == .terminal else { return }
        SessionLauncher.resume(AgentSession(kind: .claudeCode, id: sessionID, title: nil, transcript: nil, startedAt: nil, directory: directory),
                               fallbackDirectory: directory)
    }

    private static func retrying<T>(_ attempt: () async throws -> T) async throws -> T {
        var delay = 2.0
        for _ in 0..<6 {
            do { return try await attempt() } catch is URLError {
                await cloudPause(delay)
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
        let state = SavedState(machines: machines, handovers: handovers)
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: Self.stateURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.stateURL.path)
    }
}

/// `tar` from macOS, for the hand-over bundles.
enum Tar {
    static func create(from directory: URL) throws -> Data {
        let result = run(["-czf", "-", "-C", directory.path, "."], input: nil)
        guard result.status == 0 else { throw CloudError.gitFailed("tar: \(result.error)") }
        return result.data
    }

    static func extract(_ archive: Data, into directory: URL) throws {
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
        if let input {
            DispatchQueue.global().async {
                try? stdin.fileHandleForWriting.write(contentsOf: input)
                try? stdin.fileHandleForWriting.close()
            }
        }
        var errorData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errorData = error.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        return (process.terminationStatus, data, String(decoding: errorData, as: UTF8.self))
    }
}
