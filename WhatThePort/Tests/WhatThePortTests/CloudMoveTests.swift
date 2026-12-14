import Foundation
import Testing
@testable import WhatThePort

/// A cloud computer that's a folder on this Mac: it runs the real scripts in
/// bash with its own home, so a hand-over goes all the way out and back.
private final class LocalCloud: CloudProvider, @unchecked Sendable {
    let kind = CloudProviderKind.vercel
    let home: URL
    private let root: String
    private let lock = NSLock()
    private var running: [String: Process] = [:]
    private(set) var uploads: [Int] = []
    private(set) var stops = 0
    /// Called on the cloud's side once the first copy is in place.
    var afterSetup: @Sendable () async -> Void = {}
    var failFinish = false
    var failCollect = false
    /// Each start runs, but the Mac never hears back.
    var loseStartReply = false
    var failStart = false
    /// Conversations whose start fails while others work.
    var failStartOf: String?
    var onStart: @Sendable () async -> Void = {}

    init(home: URL, root: String, claude: String) throws {
        self.home = home
        self.root = root
        let bin = home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try claude.write(to: bin.appendingPathComponent("claude"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("claude").path)
    }

    func verify() async throws {}
    func wake(existing: CloudMachine?, name: String, allowCreate: Bool) async throws -> CloudMachine { CloudMachine(provider: .vercel, id: "local") }

    func run(_ script: String, on machine: CloudMachine, timeout: Int) async throws -> CloudCommandResult {
        var script = script
        let isSetup = script.contains("git init -q")
        if isSetup {
            // The Mac's own path exists here, so without this setup would empty the real project.
            let path = "\nP=\(Shell.quote(root))\n"
            guard script.contains(path) else { throw CloudError.commandFailed("refusing to run setup on the Mac's project") }
            script = script.replacingOccurrences(of: path, with: "\nP='/nonexistent-whattheport/projects/demo'\n")
        }
        if failFinish, script.contains("git apply --index") { throw CloudError.commandFailed("finish boom") }
        if failCollect, script.contains("git diff --cached") { throw CloudError.commandFailed("collect boom") }
        let process = make(script)
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        if isSetup { await afterSetup() }
        return CloudCommandResult(exitCode: Int(process.terminationStatus), stdout: text, output: text)
    }

    func start(_ script: String, on machine: CloudMachine) async throws -> String {
        await onStart()
        if failStart || failStartOf.map(script.contains) == true { throw CloudError.commandFailed("start boom") }
        let process = make(script)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let id = "\(process.processIdentifier)"
        lock.withLock { running[id] = process }
        if loseStartReply {
            try await waitForClaude()
            throw CloudError.transient("the Mac slept")
        }
        return id
    }

    func isRunning(_ handle: String, on machine: CloudMachine) async throws -> Bool { lock.withLock { running[handle]?.isRunning == true } }

    func upload(archive: Data, into directory: String, on machine: CloudMachine) async throws {
        lock.withLock { uploads.append(archive.count) }
        let folder = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Tar.extract(archive, into: folder)
    }

    func download(_ path: String, from machine: CloudMachine) async throws -> Data { try Data(contentsOf: URL(fileURLWithPath: path)) }
    func stop(_ machine: CloudMachine) async throws { lock.withLock { stops += 1 } }

    /// Waits for every Claude started here to end its turn.
    func waitForClaude() async throws {
        for _ in 0..<100 where lock.withLock({ running.values.contains(where: \.isRunning) }) { try await Task.sleep(for: .milliseconds(100)) }
    }

    /// Conversations and tokens still on the cloud computer.
    func leftovers() -> [String] {
        ["\(home.path)/.claude/projects", "\(home.path)/.whattheport"].flatMap { folder in
            (FileManager.default.enumerator(atPath: folder)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".jsonl") || $0.contains("token-") }
        }
    }

    private func make(_ script: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "sudo() { return 1; }\nexport -f sudo\n" + script]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        return process
    }
}

/// One project with Claude working in it, and everything the hand-over told
/// the person and did to their Mac.
@MainActor
private final class Mac {
    let repo: URL
    let root: String
    let transcript: URL
    let cloud: LocalCloud
    let stateURL: URL
    let session = "11111111-2222-3333-4444-555555555555"
    var harness = AgentHarness.conductor
    var working = true
    var tokenProblem: CloudError?
    var sleepHold: TimeInterval = 25
    var switchOverTime: TimeInterval = 15
    /// A second chat working in the same project.
    var second: String?
    var pid: pid_t = 999
    var terminated: [pid_t] = []
    var reopened: [(id: String, prompt: String?)] = []
    var blocked: [String] = []
    var notes: [CloudNote] = []
    var returnFailures: [String] = []
    var rejectedToken = false
    private(set) lazy var center = CloudHandoverCenter(environment: environment, observeLid: false)

    static let said = "The button is blue now."

    /// `claude` is what the stand-in does after checking its token.
    init(_ tests: CloudHandoverTests, claude: String? = nil) throws {
        repo = try tests.makeRepository()
        root = try ProjectSnapshot.root(of: repo.path)
        let folder = try tests.temporaryFolder()
        transcript = folder.appendingPathComponent("\(session).jsonl")
        stateURL = folder.appendingPathComponent("state.json")
        try "{\"type\":\"user\"}\n".write(to: transcript, atomically: true, encoding: .utf8)
        let said = #"{"type":"assistant","message":{"content":[{"type":"text","text":"\#(Self.said)"}]}}"#
        cloud = try LocalCloud(home: tests.temporaryFolder(), root: root, claude: """
        #!/bin/bash
        [ "$CLAUDE_CODE_OAUTH_TOKEN" = sk-ant-oat01-123456789012345678901234567890 ] || exit 9
        T=$(find "$HOME/.claude/projects" -name '\(session).jsonl' -print -quit)
        \(claude ?? "echo blue > button.txt\necho '\(said)' >> \"$T\"")
        """)
    }

    private var environment: CloudEnvironment {
        CloudEnvironment(
            stateURL: stateURL, isEnabled: { true }, providerKind: { .vercel }, makeProvider: { [cloud] _ in cloud },
            claudeToken: { "sk-ant-oat01-123456789012345678901234567890" }, tokenProblem: { self.tokenProblem },
            candidates: { self.working ? [LiveClaudeSession(pid: self.pid, sessionID: self.session, directory: self.repo.path, busy: true, harness: self.harness, name: "x")]
                + (self.second.map { [LiveClaudeSession(pid: 1000, sessionID: $0, directory: self.repo.path, busy: true, harness: self.harness, name: "y")] } ?? []) : [] },
            transcriptFor: { id, _ in self.transcript.deletingLastPathComponent().appendingPathComponent("\(id).jsonl") },
            terminateLocal: { self.terminated += $0 }, reopen: { self.reopened.append(($0, $3)) },
            playCue: { _ in }, recordUsage: {}, announceHandover: { _, _, _ in }, announceBlocked: { self.blocked.append($0) },
            announceNote: { self.notes.append($0) }, announceReturnFailed: { project, _ in self.returnFailures.append(project) },
            rejectToken: { self.rejectedToken = true }, retryDelay: { _ in }, shouldReopen: { true }, sleepHold: sleepHold, switchOverTime: switchOverTime)
    }

    func append(_ line: String) throws {
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + "\n").utf8))
        try handle.close()
    }

    func file(_ name: String) -> String? { try? String(contentsOf: repo.appendingPathComponent(name), encoding: .utf8) }
}

extension CloudHandoverTests {
    /// Claude keeps working while the project copies. What it did meanwhile
    /// goes too, and the cloud's work comes back with a note and a prompt.
    @Test @MainActor func movesWhatClaudeDidWhileCopyingAndBringsTheWorkBack() async throws {
        let mac = try Mac(self)
        mac.cloud.afterSetup = { @MainActor in
            #expect(mac.terminated.isEmpty, "Claude works on the Mac until its project has been copied")
            #expect(mac.cloud.leftovers().allSatisfy { !$0.contains("token-") }, "The token only goes once Claude is about to start there")
            try? "half done\n".write(to: mac.repo.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
            try? mac.append("{\"type\":\"user\",\"n\":2}")
        }
        mac.center.handOver(reason: .sleeping)
        await mac.center.waitForIdle()
        #expect(mac.terminated == [999])
        #expect(mac.center.phase == .inCloud)
        #expect(mac.center.pendingCleanups.isEmpty, "Nothing may clean up a conversation that's running")
        #expect(mac.blocked.isEmpty && mac.notes.isEmpty)
        #expect(mac.cloud.uploads.count == 2)

        try await mac.cloud.waitForClaude()
        #expect(try String(contentsOf: mac.cloud.home.appendingPathComponent("whattheport/\(mac.root.drop { $0 == "/" })/app.txt"), encoding: .utf8) == "half done\n")
        mac.center.bringBack()
        await mac.center.waitForIdle()

        #expect(mac.file("button.txt") == "blue\n" && mac.file("app.txt") == "half done\n")
        let lines = try String(contentsOf: mac.transcript, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 3 && lines[1].contains("\"n\":2") && lines[2].contains(Mac.said), "Nothing lost, nothing twice")
        let note = try #require(mac.notes.first)
        #expect(mac.notes.count == 1 && mac.center.notes == [note])
        #expect(note.kind == .returned && note.message == Mac.said)
        #expect(note.changes == ProjectSnapshot.Outcome.applied(files: 1).summary)
        #expect(note.prompt.contains("tell me what you did"))
        #expect(note.canOpen && !note.reopened, "Conductor needs the person to send the message")
        #expect(mac.cloud.leftovers().isEmpty)
        #expect(mac.cloud.stops == 1)

        // Kept across a relaunch until it's dealt with.
        let relaunched = CloudHandoverCenter(environment: {
            var env = CloudEnvironment.live; env.stateURL = mac.stateURL; env.isEnabled = { false }; return env
        }(), observeLid: false)
        #expect(relaunched.notes.map(\.id) == [mac.session])
        mac.center.dismiss(note)
        #expect(mac.center.notes.isEmpty)
    }

    /// The case that lost people's work: the Mac sleeps before the project is there.
    @Test @MainActor func runningOutOfTimeLeavesClaudeWorkingOnTheMac() async throws {
        let mac = try Mac(self)
        mac.sleepHold = 5 // Less than switching over needs.
        mac.center.handOver(reason: .sleeping)
        await mac.center.waitForIdle()
        #expect(mac.terminated.isEmpty, "Claude must never be stopped without time to start it in the cloud")
        #expect(mac.reopened.isEmpty && mac.notes.isEmpty)
        #expect(mac.center.phase == .idle && mac.center.handovers.isEmpty)
        #expect(mac.blocked.count == 1 && mac.blocked[0].contains(CloudError.outOfTime.localizedDescription))
        #expect(mac.blocked[0].contains(mac.repo.lastPathComponent))
        #expect(mac.cloud.leftovers().isEmpty && mac.center.pendingCleanups.isEmpty)
        #expect(mac.cloud.stops == 1)
        #expect(Git.run(["for-each-ref", "refs/whattheport"], in: mac.root).output.isEmpty)
    }

    @Test @MainActor func openingTheLidOrFinishingFirstLeavesClaudeAlone() async throws {
        let opened = try Mac(self)
        opened.cloud.afterSetup = { @MainActor in opened.center.bringBack() }
        opened.center.handOver(reason: .sleeping)
        await opened.center.waitForIdle()
        #expect(opened.terminated.isEmpty && opened.blocked.isEmpty && opened.notes.isEmpty)
        #expect(opened.center.phase == .idle && opened.cloud.leftovers().isEmpty)

        let finished = try Mac(self)
        finished.cloud.afterSetup = { @MainActor in finished.working = false }
        finished.center.handOver(reason: .lidClosing)
        await finished.center.waitForIdle()
        #expect(finished.terminated.isEmpty && finished.blocked.isEmpty && finished.notes.isEmpty)
        #expect(finished.center.phase == .idle && finished.cloud.leftovers().isEmpty)
    }

    /// Claude was stopped and then couldn't start there: say so, for each chat.
    @Test @MainActor func aFailedSwitchOverGivesTheChatBackAndSaysWhy() async throws {
        let mac = try Mac(self)
        mac.harness = .terminal
        mac.cloud.failFinish = true
        mac.center.handOver(reason: .lidClosing)
        await mac.center.waitForIdle()
        #expect(mac.terminated == [999])
        #expect(mac.reopened.map(\.id) == [mac.session])
        #expect(mac.reopened.first?.prompt == CloudScripts.moveFailedPrompt)
        let note = try #require(mac.notes.first)
        #expect(note.kind == .couldNotMove && note.message?.contains("finish boom") == true)
        #expect(note.reopened && !note.canOpen)
        #expect(mac.center.handovers.isEmpty && mac.cloud.leftovers().isEmpty)
        #expect(Git.run(["for-each-ref", "refs/whattheport"], in: mac.root).output.isEmpty)
    }

    /// The Mac slept as Claude started, and only heard the start "fail" hours
    /// later. Claude worked there all along, so that work comes back.
    @Test @MainActor func aStartThatNeverAnsweredKeepsTheWorkItDid() async throws {
        let mac = try Mac(self)
        mac.cloud.loseStartReply = true
        mac.center.handOver(reason: .sleeping)
        await mac.center.waitForIdle()
        #expect(mac.file("button.txt") == "blue\n")
        #expect(mac.notes.map(\.kind) == [.returned] && mac.notes.first?.message == Mac.said)
        #expect(mac.center.phase == .idle && mac.cloud.leftovers().isEmpty)
    }

    @Test @MainActor func aStartThatReallyFailedGivesTheChatBack() async throws {
        let mac = try Mac(self)
        mac.harness = .terminal
        mac.cloud.failStart = true
        // The chat was closed and resumed while its project copied.
        mac.cloud.afterSetup = { @MainActor in mac.pid = 1234 }
        mac.center.handOver(reason: .lidClosing)
        await mac.center.waitForIdle()
        #expect(mac.terminated == [1234], "Only the process that's running now may be stopped")
        #expect(mac.notes.map(\.kind) == [.couldNotMove])
        #expect(mac.reopened.map(\.prompt) == [CloudScripts.moveFailedPrompt])
        #expect(mac.center.phase == .idle && mac.cloud.leftovers().isEmpty)
        #expect(mac.cloud.stops == 1)
    }

    /// One of two chats in a project starts: its work is kept, and the other
    /// is told it never ran, without its token waiting in the cloud.
    @Test @MainActor func oneChatFailingToStartKeepsTheOthersWork() async throws {
        let mac = try Mac(self)
        let second = "99999999-2222-3333-4444-555555555555"
        mac.second = second
        mac.cloud.failStartOf = second
        try "{\"type\":\"user\"}\n".write(to: mac.transcript.deletingLastPathComponent().appendingPathComponent("\(second).jsonl"), atomically: true, encoding: .utf8)
        mac.center.handOver(reason: .lidClosing)
        await mac.center.waitForIdle()
        try await mac.cloud.waitForClaude()
        #expect(mac.center.phase == .inCloud)
        #expect(mac.cloud.leftovers().allSatisfy { !$0.contains("token-") })
        mac.center.bringBack()
        await mac.center.waitForIdle()
        #expect(mac.file("button.txt") == "blue\n")
        let first = try #require(mac.notes.first { $0.id == mac.session }), other = try #require(mac.notes.first { $0.id == second })
        #expect(first.kind == .returned && first.message == Mac.said)
        #expect(other.kind == .couldNotMove && other.prompt == CloudScripts.moveFailedPrompt && other.changes == nil)
    }

    /// Claude can edit files and crash before it says anything.
    @Test @MainActor func crashingBeforeSayingAnythingIsNotCalledNeverStarted() async throws {
        let mac = try Mac(self, claude: "echo blue > button.txt\nexit 1")
        mac.center.handOver(reason: .lidClosing)
        await mac.center.waitForIdle()
        try await mac.cloud.waitForClaude()
        mac.center.bringBack()
        await mac.center.waitForIdle()
        let note = try #require(mac.notes.first)
        #expect(note.kind == .returned && note.changes == ProjectSnapshot.Outcome.applied(files: 1).summary)
        #expect(note.prompt.contains("stopped early"))
    }

    @Test @MainActor func openingTheLidWhileClaudeStartsStillBringsItBack() async throws {
        let mac = try Mac(self)
        mac.cloud.onStart = { @MainActor in mac.center.bringBack() }
        mac.center.handOver(reason: .lidClosing)
        await mac.center.waitForIdle()
        #expect(mac.center.phase == .idle && mac.center.handovers.isEmpty)
        #expect(mac.notes.count == 1)
    }

    /// What happened on 2 December: the cloud refused the token straight away.
    @Test @MainActor func aRefusedTokenIsReportedAndRemembered() async throws {
        let error = #"{"type":"assistant","isApiErrorMessage":true,"apiError":"invalid_credential_header","message":{"content":[{"type":"text","text":"Invalid auth token"}]}}"#
        let mac = try Mac(self, claude: "echo '\(error)' >> \"$T\"\nexit 1")
        mac.center.handOver(reason: .lidClosing)
        await mac.center.waitForIdle()
        try await mac.cloud.waitForClaude()
        mac.center.bringBack()
        await mac.center.waitForIdle()
        #expect(mac.rejectedToken)
        let note = try #require(mac.notes.first)
        #expect(note.kind == .failedInCloud && note.message == "Invalid auth token")
        #expect(note.prompt.contains("stopped early"))

        // Known to be bad: nothing is copied or stopped next time.
        mac.tokenProblem = .rejectedClaudeToken
        mac.center.handOver(reason: .lidClosing)
        await mac.center.waitForIdle()
        #expect(mac.terminated == [999] && mac.cloud.uploads.count == 2)
        #expect(mac.blocked == [CloudError.rejectedClaudeToken.localizedDescription])
    }

    @Test @MainActor func aReturnThatFailsSaysSoAndCanBeRetried() async throws {
        let mac = try Mac(self)
        mac.center.handOver(reason: .lidClosing)
        await mac.center.waitForIdle()
        try await mac.cloud.waitForClaude()
        mac.cloud.failCollect = true
        mac.center.bringBack()
        await mac.center.waitForIdle()
        #expect(mac.returnFailures == [mac.repo.lastPathComponent] && mac.notes.isEmpty)
        #expect(mac.center.handovers.first?.state == .failed)
        mac.cloud.failCollect = false
        mac.center.bringBack()
        await mac.center.waitForIdle()
        #expect(mac.file("button.txt") == "blue\n" && mac.notes.count == 1)
    }

    /// A clean-up left from an earlier hand-over of the same chat must run
    /// before the new one starts, not stop it and delete its conversation.
    @Test @MainActor func anOldCleanupDoesNotTouchANewRun() async throws {
        let mac = try Mac(self)
        struct Cleanup: Encodable { let handoverID: String; let machine: CloudMachine; let sessions: [String] }
        struct Saved: Encodable { let machines: [String: CloudMachine]; let handovers: [Handover]; let pendingCleanups: [Cleanup] }
        let machine = CloudMachine(provider: .vercel, id: "local")
        try JSONEncoder().encode(Saved(machines: ["vercel": machine], handovers: [],
                                       pendingCleanups: [Cleanup(handoverID: "old", machine: machine, sessions: [mac.session])])).write(to: mac.stateURL)
        #expect(mac.center.pendingCleanups.count == 1)
        mac.center.handOver(reason: .lidClosing)
        await mac.center.waitForIdle()
        #expect(mac.center.pendingCleanups.isEmpty && mac.center.phase == .inCloud)
        try await mac.cloud.waitForClaude()
        mac.center.bringBack()
        await mac.center.waitForIdle()
        #expect(mac.notes.first?.message == Mac.said)
    }

    @Test func sendsOnlyTheEndOfAConversationUnlessItWasRewritten() throws {
        let source = try temporaryFolder()
        let transcript = source.appendingPathComponent("s.jsonl")
        let extras = source.appendingPathComponent("s/subagents")
        try FileManager.default.createDirectory(at: extras, withIntermediateDirectories: true)
        try "one\n".write(to: transcript, atomically: true, encoding: .utf8)
        try "a".write(to: extras.appendingPathComponent("a.jsonl"), atomically: true, encoding: .utf8)
        let first = try temporaryFolder()
        let copy = try ConversationCopy.start(session: "s", transcript: transcript, into: first)
        #expect(try String(contentsOf: first.appendingPathComponent("s.jsonl"), encoding: .utf8) == "one\n")
        #expect(FileManager.default.fileExists(atPath: first.appendingPathComponent("s/subagents/a.jsonl").path))

        let same = try temporaryFolder()
        #expect(try copy.finish(into: same) == 4)
        #expect(try FileManager.default.contentsOfDirectory(atPath: same.path).isEmpty)

        try "one\ntwo\n".write(to: transcript, atomically: true, encoding: .utf8)
        try "b".write(to: extras.appendingPathComponent("b.jsonl"), atomically: true, encoding: .utf8)
        let longer = try temporaryFolder()
        #expect(try copy.finish(into: longer) == 8)
        #expect(try String(contentsOf: longer.appendingPathComponent("s.tail"), encoding: .utf8) == "two\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: longer.appendingPathComponent("s/subagents").path) == ["b.jsonl"])

        try "new\ntwo\nthree\n".write(to: transcript, atomically: true, encoding: .utf8)
        let rewritten = try temporaryFolder()
        #expect(try copy.finish(into: rewritten) == 14)
        #expect(try String(contentsOf: rewritten.appendingPathComponent("s.jsonl"), encoding: .utf8) == "new\ntwo\nthree\n")
        #expect(!FileManager.default.fileExists(atPath: rewritten.appendingPathComponent("s.tail").path))
    }

    @Test func readsTheLastThingClaudeSaid() {
        let turns = """
        {"type":"assistant","message":{"content":[{"type":"text","text":"First"}]}}
        {"type":"assistant","message":{"content":[{"type":"text","text":" Done. "}]}}
        {"type":"assistant","isSidechain":true,"message":{"content":[{"type":"text","text":"a subagent"}]}}
        {"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash"}]}}
        not json
        """
        #expect(TranscriptMerge.lastMessage(in: Data(turns.utf8)) == .init(text: "Done."))
        #expect(TranscriptMerge.lastMessage(in: Data()) == nil)
        let limit = #"{"type":"assistant","isApiErrorMessage":true,"error":"rate_limit","message":{"content":[{"type":"text","text":"You've hit your limit"}]}}"#
        #expect(TranscriptMerge.lastMessage(in: Data(limit.utf8)) == .init(text: "You've hit your limit", isError: true))
    }

    @Test func repairsATokenWrappedByANarrowTerminal() {
        let token = "sk-ant-oat01-" + String(repeating: "aB3_", count: 23) + "-AA"
        #expect(ClaudeToken.clean(token) == token)
        #expect(ClaudeToken.clean(String(token.prefix(90)) + "\n" + String(token.dropFirst(90)) + "\n") == token)
        #expect(ClaudeToken.clean("sk-ant-oat01-" + String(repeating: "a", count: 40) + "\u{1b}[0m") == nil)
        #expect(ClaudeToken.clean("nope") == nil)
        #expect(ClaudeToken.State.ready.problem == nil)
        #expect(ClaudeToken.State.damaged.problem?.localizedDescription == CloudError.damagedClaudeToken.localizedDescription)
    }

    @Test func linksToTheExactConductorChat() throws {
        let chat = ConductorChat(workspace: "w-1", session: "s-1")
        #expect(chat.url?.absoluteString == "conductor://workspace?id=w-1&session=s-1")
        #expect(ConductorChat(workspace: "w-1", session: nil).url?.absoluteString == "conductor://workspace?id=w-1")
    }

    @Test func notesReadAsPlainText() {
        let note = CloudNote(sessionID: "s", project: "app", title: nil, directory: "/", harness: .conductor, conductorChat: nil, kind: .returned,
                             message: "## Done\n\n**All** tests `pass`.\n```\n", changes: nil, prompt: "", reopened: false)
        #expect(note.plainMessage == "Done All tests pass.")
    }

    /// A project moved by hand copies before stopping Claude, ignores the lid
    /// opening while copying or while in the cloud, and returns with a note.
    @Test @MainActor func manualMoveIgnoresLidOpenAndReturnsWithNote() async throws {
        let mac = try Mac(self)
        mac.cloud.afterSetup = { @MainActor in
            #expect(mac.terminated.isEmpty, "Manual moves also copy before stopping Claude")
            mac.center.lidOpened()
        }
        mac.center.handOver(reason: .manual, roots: [mac.root])
        await mac.center.waitForIdle()
        #expect(mac.terminated == [999])
        #expect(mac.center.handovers.count == 1 && mac.center.handovers[0].byHand == true)
        try await mac.cloud.waitForClaude()

        mac.center.lidOpened()
        await mac.center.waitForIdle()
        #expect(mac.center.handovers.count == 1, "Opening the lid must leave a manual move in the cloud")

        mac.center.bringBack([mac.center.handovers[0].id])
        await mac.center.waitForIdle()
        #expect(mac.center.handovers.isEmpty && mac.center.phase == .idle)
        #expect(mac.file("button.txt") == "blue\n")
        #expect(mac.notes.count == 1 && mac.notes[0].kind == .returned && mac.notes[0].message == Mac.said)
    }

    /// When a repository and a nested repository move together, the outer one
    /// always unpacks before the inner one, even when the inner one is smaller.
    @Test @MainActor func nestedRepositoriesMoveOuterBeforeInner() async throws {
        let outer = try makeRepository()
        // Make the outer repo larger so size-order alone would pick inner first.
        try Data(repeating: 65, count: 64 * 1024).write(to: outer.appendingPathComponent("big.bin"))
        let inner = outer.appendingPathComponent("trees/fix")
        try FileManager.default.createDirectory(at: inner.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: makeRepository(), to: inner)
        let outerRoot = try ProjectSnapshot.root(of: outer.path)
        let innerRoot = try ProjectSnapshot.root(of: inner.path)
        let folder = try temporaryFolder()
        let t1 = folder.appendingPathComponent("s1.jsonl"), t2 = folder.appendingPathComponent("s2.jsonl")
        try "{\"type\":\"user\"}\n".write(to: t1, atomically: true, encoding: .utf8)
        try "{\"type\":\"user\"}\n".write(to: t2, atomically: true, encoding: .utf8)

        final class OrderProvider: CloudProvider, @unchecked Sendable {
            let kind = CloudProviderKind.vercel
            private let lock = NSLock()
            private var order: [String] = []
            var setupOrder: [String] { lock.withLock { order } }
            func verify() async throws {}
            func wake(existing: CloudMachine?, name: String, allowCreate: Bool) async throws -> CloudMachine { CloudMachine(provider: .vercel, id: "vm") }
            func run(_ script: String, on machine: CloudMachine, timeout: Int) async throws -> CloudCommandResult {
                if script.contains("git init -q"), let line = script.split(separator: "\n").first(where: { $0.hasPrefix("P=") }) {
                    lock.withLock { order.append(String(line.dropFirst(2))) }
                }
                return CloudCommandResult(exitCode: 0, stdout: "/remote/repo\n", output: "/remote/repo\n")
            }
            func start(_ script: String, on machine: CloudMachine) async throws -> String { "1" }
            func isRunning(_ handle: String, on machine: CloudMachine) async throws -> Bool { false }
            func upload(archive: Data, into directory: String, on machine: CloudMachine) async throws {}
            func download(_ path: String, from machine: CloudMachine) async throws -> Data { Data() }
            func stop(_ machine: CloudMachine) async throws {}
        }

        let provider = OrderProvider()
        let live = [
            LiveClaudeSession(pid: 1, sessionID: "s1", directory: outerRoot, busy: true, harness: .conductor, name: "outer"),
            LiveClaudeSession(pid: 2, sessionID: "s2", directory: innerRoot, busy: true, harness: .conductor, name: "inner"),
        ]
        let center = CloudHandoverCenter(environment: CloudEnvironment(
            stateURL: folder.appendingPathComponent("state.json"), isEnabled: { true }, providerKind: { .vercel },
            makeProvider: { _ in provider }, claudeToken: { "token" }, tokenProblem: { nil }, candidates: { live },
            transcriptFor: { id, _ in id == "s1" ? t1 : t2 }, terminateLocal: { _ in }, reopen: { _, _, _, _ in },
            playCue: { _ in }, recordUsage: {}, announceHandover: { _, _, _ in }, announceBlocked: { _ in },
            announceNote: { _ in }, announceReturnFailed: { _, _ in }, rejectToken: {}, retryDelay: { _ in }, shouldReopen: { false }
        ), observeLid: false)

        center.handOver(reason: .manual)
        await center.waitForIdle()
        #expect(provider.setupOrder == [Shell.quote(outerRoot), Shell.quote(innerRoot)])
    }

    /// Going to sleep with nothing working must never leave a stale deadline
    /// that causes a later sleep-triggered hand-over to fail with outOfTime.
    @Test @MainActor func sleepingWithNoWorkDoesNotPoisonNextSleepHandover() async throws {
        let mac = try Mac(self)
        mac.sleepHold = 4
        mac.switchOverTime = 2
        mac.working = false
        mac.center.handOver(reason: .sleeping)
        await mac.center.waitForIdle()
        #expect(mac.center.handovers.isEmpty)

        // Wait past the point where a leaked deadline from the first sleep
        // would leave less than switchOverTime, then sleep with work.
        try await Task.sleep(for: .milliseconds(2200))
        mac.working = true
        mac.center.handOver(reason: .sleeping)
        await mac.center.waitForIdle()
        #expect(mac.center.phase == .inCloud && mac.center.handovers.count == 1)
        #expect(mac.blocked.isEmpty)
    }

    /// A failed return of a finished project still stops the cloud machine it woke.
    @Test @MainActor func failedReturnOfFinishedWorkStillStopsMachine() async throws {
        let mac = try Mac(self)
        mac.center.handOver(reason: .manual, roots: [mac.root])
        await mac.center.waitForIdle()
        try await mac.cloud.waitForClaude()
        await mac.center.checkProgress()
        #expect(mac.center.handovers.first?.hasEnded == true)
        #expect(mac.cloud.stops == 1)

        mac.cloud.failCollect = true
        mac.center.bringBack([mac.center.handovers[0].id])
        await mac.center.waitForIdle()
        #expect(mac.center.handovers.first?.state == .failed)
        #expect(mac.cloud.stops == 2, "Waking the machine for a failed return of finished work must stop it again")
    }
}
