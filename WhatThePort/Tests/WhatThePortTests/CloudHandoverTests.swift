import AppKit
import Testing
@testable import WhatThePort

/// Everything in a hand-over except the providers' HTTP calls: finding live
/// sessions, Git snapshots, the cloud scripts (run locally in bash with a
/// stand-in `claude`), and bringing the work home.
struct CloudHandoverTests {
    @Test func encodesProjectFoldersLikeClaudeCode() {
        #expect(ClaudeTranscripts.folderName(for: "/Users/tom/conductor/workspaces/what-the-port/muscat")
                == "-Users-tom-conductor-workspaces-what-the-port-muscat")
        #expect(ClaudeTranscripts.folderName(for: "/Users/a b/my_app.v2/@x") == "-Users-a-b-my-app-v2--x")
        #expect(ClaudeTranscripts.folderName(for: "/Users/tom/Größe") == "-Users-tom-Gr--e")
    }

    @Test func readsLiveSessionFiles() throws {
        let terminal: (pid_t, String) -> AgentHarness = { AgentHarness.classify(entrypoint: $1, executable: "/Users/tom/.local/bin/claude", parent: "/bin/zsh") }
        let json = Data(#"{"pid":4242,"sessionId":"abc-123","cwd":"/Users/tom/app","status":"busy","entrypoint":"cli","kind":"interactive","name":"Fix login"}"#.utf8)
        let session = try #require(LiveAgentSessions.parse(json, isAlive: { _ in true }, harness: terminal))
        #expect(session == LiveClaudeSession(pid: 4242, sessionID: "abc-123", directory: "/Users/tom/app", busy: true, harness: .terminal, name: "Fix login"))

        let idleApp = Data(#"{"pid":7,"sessionId":"x","cwd":"/a","status":"idle","entrypoint":"sdk-ts"}"#.utf8)
        let parsed = try #require(LiveAgentSessions.parse(idleApp, isAlive: { _ in true }, harness: terminal))
        #expect(!parsed.busy && parsed.harness == .other)

        #expect(LiveAgentSessions.parse(json, isAlive: { _ in false }, harness: terminal) == nil)
        #expect(LiveAgentSessions.parse(Data("{}".utf8), isAlive: { _ in true }, harness: terminal) == nil)
    }

    /// Process paths as seen on Tom's Mac on 2026-12-01.
    @Test func tellsWhichAppRunsASession() {
        let support = "/Users/tom/Library/Application Support/com.conductor.app"
        #expect(AgentHarness.classify(entrypoint: "sdk-ts", executable: support + "/agent-binaries/claude/2.1.331/claude",
                                      parent: support + "/bin/.internal/conductor-runtime") == .conductor)
        #expect(AgentHarness.classify(entrypoint: "sdk-ts", executable: "", parent: support + "/bin/.internal/conductor-runtime") == .conductor)
        #expect(AgentHarness.classify(entrypoint: "cli", executable: "/Users/tom/.local/bin/claude", parent: "/bin/zsh") == .terminal)
        #expect(AgentHarness.classify(entrypoint: "sdk-ts", executable: "/Applications/Editor.app/claude", parent: "/Applications/Editor.app/Editor") == .other)
        #expect(AgentHarness.terminal.canMove && AgentHarness.conductor.canMove && !AgentHarness.other.canMove)
    }

    /// The native installer's process is named after its version, so the path decides.
    @Test func recognisesClaudeCodeByItsExecutable() {
        #expect(LiveAgentSessions.isClaudeExecutable("/Users/tom/.local/share/claude/versions/2.1.333"))
        #expect(LiveAgentSessions.isClaudeExecutable("/Users/tom/Library/Application Support/com.conductor.app/agent-binaries/claude/2.1.331/claude"))
        #expect(LiveAgentSessions.isClaudeExecutable("/opt/homebrew/bin/node"))
        #expect(!LiveAgentSessions.isClaudeExecutable("/usr/bin/python3"))
        #expect(!LiveAgentSessions.isClaudeExecutable(""))
    }

    @Test func mergesOnlyTheCloudsNewTurns() throws {
        let folder = try temporaryFolder()
        let local = folder.appendingPathComponent("s.jsonl")
        try Data("a\nb\n".utf8).write(to: local)
        try TranscriptMerge.merge(cloud: Data("a\nb\nc\nd\n".utf8), originalBytes: 4, into: local)
        #expect(try String(contentsOf: local, encoding: .utf8) == "a\nb\nc\nd\n")

        // Something written on the Mac meanwhile stays, and the cloud's turns follow it.
        try Data("a\nb\nmac".utf8).write(to: local)
        try TranscriptMerge.merge(cloud: Data("a\nb\ncloud\n".utf8), originalBytes: 4, into: local)
        #expect(try String(contentsOf: local, encoding: .utf8) == "a\nb\nmac\ncloud\n")

        // Nothing new in the cloud: nothing changes.
        #expect(try TranscriptMerge.merge(cloud: Data("a\n".utf8), originalBytes: 4, into: local) == 0)
    }

    @Test func snapshotsWithoutTouchingTheIndexAndLeavesIgnoredFilesBehind() throws {
        let repo = try makeRepository()
        try "changed\n".write(to: repo.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
        try "new\n".write(to: repo.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        try "SECRET=1\n".write(to: repo.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        let before = Git.run(["status", "--porcelain"], in: repo.path).output

        let root = try ProjectSnapshot.root(of: repo.path)
        let snapshot = try ProjectSnapshot.take(root: root, id: "test1")
        #expect(Git.run(["status", "--porcelain"], in: repo.path).output == before)
        #expect(snapshot.branch == "main")
        #expect(Git.run(["rev-parse", "--verify", "-q", snapshot.ref], in: root).output == snapshot.commit)

        let unpacked = try temporaryFolder()
        try Tar.extract(snapshot.archive(), into: unpacked)
        #expect(try String(contentsOf: unpacked.appendingPathComponent("app.txt"), encoding: .utf8) == "changed\n")
        #expect(FileManager.default.fileExists(atPath: unpacked.appendingPathComponent("new.txt").path))
        #expect(!FileManager.default.fileExists(atPath: unpacked.appendingPathComponent(".env").path))

        snapshot.release()
        #expect(Git.run(["rev-parse", "--verify", "-q", snapshot.ref], in: root).status != 0)
        #expect(throws: CloudError.self) { try ProjectSnapshot.root(of: unpacked.path) }
    }

    @Test func appliesTheCloudsChangesOrPutsThemOnABranch() throws {
        // Untouched project: changes land in the working tree.
        let repo = try makeRepository()
        let snapshot = try ProjectSnapshot.take(root: ProjectSnapshot.root(of: repo.path), id: "t2")
        let patch = try cloudPatch(from: snapshot) { folder in
            try "from the cloud\n".write(to: folder.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
            try "added\n".write(to: folder.appendingPathComponent("cloud.txt"), atomically: true, encoding: .utf8)
        }
        #expect(try snapshot.apply(patch: patch, stamp: "20261130-2200") == .applied(files: 2))
        #expect(try String(contentsOf: repo.appendingPathComponent("app.txt"), encoding: .utf8) == "from the cloud\n")
        #expect(try String(contentsOf: repo.appendingPathComponent("cloud.txt"), encoding: .utf8) == "added\n")

        // Edited on the Mac meanwhile: the working tree stays, the cloud's work goes on a branch.
        let other = try makeRepository()
        let second = try ProjectSnapshot.take(root: ProjectSnapshot.root(of: other.path), id: "t3")
        let secondPatch = try cloudPatch(from: second) { folder in
            try "from the cloud\n".write(to: folder.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
        }
        try "edited on the Mac\n".write(to: other.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
        let outcome = try second.apply(patch: secondPatch, stamp: "20261130-2200")
        #expect(outcome == .branch(name: "wtp/cloud-main-20261130-2200", files: 1))
        #expect(try String(contentsOf: other.appendingPathComponent("app.txt"), encoding: .utf8) == "edited on the Mac\n")
        #expect(Git.run(["show", "wtp/cloud-main-20261130-2200:app.txt"], in: other.path).output == "from the cloud")
        // A second return the same minute gets its own branch.
        #expect(try second.apply(patch: secondPatch, stamp: "20261130-2200") == .branch(name: "wtp/cloud-main-20261130-2200-2", files: 1))

        let empty = try temporaryFolder().appendingPathComponent("empty.patch")
        try Data().write(to: empty)
        #expect(try second.apply(patch: empty, stamp: "x") == .unchanged)
    }

    @Test func branchNamesUseTheLastPartOfTheBranch() {
        #expect(ProjectSnapshot.branchName(base: "tom/login-fix", stamp: "20261130-0900") == "wtp/cloud-login-fix-20261130-0900")
        #expect(ProjectSnapshot.branchName(base: nil, stamp: "20261130-0900") == "wtp/cloud-20261130-0900")
    }

    /// The setup, run and collect scripts end to end, in bash on this Mac with
    /// a temporary home, `sudo` refused and a stand-in `claude`.
    @Test func cloudScriptsRoundTrip() throws {
        let repo = try makeRepository(subfolder: "web")
        let root = try ProjectSnapshot.root(of: repo.path)
        let snapshot = try ProjectSnapshot.take(root: root, id: "rt")
        let home = try temporaryFolder()
        let session = "11111111-2222-3333-4444-555555555555"

        // The bundle the Mac uploads, unpacked where setup expects it.
        let inbox = URL(fileURLWithPath: CloudScripts.inbox("rt"))
        try? FileManager.default.removeItem(at: inbox)
        try FileManager.default.createDirectory(at: inbox.appendingPathComponent("claude/\(session)/subagents"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: inbox) }
        try snapshot.archive().write(to: inbox.appendingPathComponent("project.tar.gz"))
        let transcript = "{\"type\":\"user\"}\n"
        try transcript.write(to: inbox.appendingPathComponent("claude/\(session).jsonl"), atomically: true, encoding: .utf8)
        try "x".write(to: inbox.appendingPathComponent("claude/\(session)/subagents/a.jsonl"), atomically: true, encoding: .utf8)

        // A stand-in Claude Code that checks its token, edits a file and adds a turn.
        let bin = home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let fake = """
        #!/bin/bash
        [ "$CLAUDE_CODE_OAUTH_TOKEN" = token-value ] || exit 9
        [ "$IS_SANDBOX" = 1 ] || exit 8
        echo "edited in the cloud" > app.txt
        T=$(find "$HOME/.claude/projects" -name '\(session).jsonl' -print -quit)
        echo '{"type":"assistant"}' >> "$T"
        """
        try fake.write(to: bin.appendingPathComponent("claude"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("claude").path)

        // A copy left by an earlier hand-over in another folder must go, so resuming by id finds one.
        let stale = home.appendingPathComponent(".claude/projects/-old-place")
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try "old".write(to: stale.appendingPathComponent("\(session).jsonl"), atomically: true, encoding: .utf8)

        let setup = bash(CloudScripts.setup(handover: "rt", root: "/nonexistent-whattheport/projects/demo", branch: "main",
                                            sessions: [(session, "web")]), home: home)
        #expect(setup.status == 0, "\(setup.output)")
        // The real path: the test's temporary folder is under /var, a symlink to /private/var.
        let project = try #require(realpath(home.appendingPathComponent("whattheport/nonexistent-whattheport/projects/demo").path, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        })
        #expect(project.hasPrefix("/private/"))
        #expect(setup.output.split(separator: "\n").last.map(String.init) == project)
        let folder = ClaudeTranscripts.folderName(for: project + "/web")
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude/projects/\(folder)/\(session).jsonl").path))
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude/projects/\(folder)/\(session)/subagents/a.jsonl").path))
        #expect(!FileManager.default.fileExists(atPath: inbox.path))
        #expect(!FileManager.default.fileExists(atPath: stale.appendingPathComponent("\(session).jsonl").path))

        // Once Claude stops on the Mac: what changed since, and the token.
        try "still going on the Mac\n".write(to: repo.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        let final = try ProjectSnapshot.take(root: root, id: "rt")
        let moreTurns = "{\"type\":\"user\",\"n\":2}\n"
        try FileManager.default.createDirectory(at: inbox.appendingPathComponent("claude"), withIntermediateDirectories: true)
        try final.changes(since: snapshot).write(to: inbox.appendingPathComponent("changes.patch"))
        try moreTurns.write(to: inbox.appendingPathComponent("claude/\(session).tail"), atomically: true, encoding: .utf8)
        try "token-value".write(to: inbox.appendingPathComponent("token"), atomically: true, encoding: .utf8)
        let finish = bash(CloudScripts.finish(handover: "rt", project: project, sessions: [session]), home: home)
        #expect(finish.status == 0, "\(finish.output)")
        #expect(!FileManager.default.fileExists(atPath: inbox.path))
        #expect(try String(contentsOfFile: project + "/web/index.html", encoding: .utf8) == "still going on the Mac\n")
        // Set up but not started yet counts as working, not as stopped.
        #expect(bash(CloudScripts.progress(sessions: [session]), home: home).output == "\(session) working\n")
        let run = bash(CloudScripts.run(handover: "rt", session: session, directory: project), home: home)
        #expect(run.status == 0)
        #expect(bash(CloudScripts.progress(sessions: [session]), home: home).output == "\(session) finished\n")
        #expect(try String(contentsOf: home.appendingPathComponent(".whattheport/\(session).exit"), encoding: .utf8) == "0\n")
        // Token file must be removed immediately once Claude launches, never left on disk during the run.
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".whattheport/token-rt-\(session)").path))

        let collect = bash(CloudScripts.collect(handover: "rt", project: project, sessions: [session]), home: home)
        #expect(collect.status == 0, "\(collect.output)")
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".whattheport/token-rt").path))
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".whattheport/token-rt-\(session)").path))
        // Remote transcript stays until cleanup runs after download+apply succeeds, so retries never lose turns.
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude/projects/\(folder)/\(session).jsonl").path))
        let archive = try Data(contentsOf: URL(fileURLWithPath: CloudScripts.outArchive("rt")))

        // Home again.
        let back = try temporaryFolder()
        try Tar.extract(archive, into: back)
        // Claude ended its turn on its own, so it's asked what it did.
        #expect(try String(contentsOf: back.appendingPathComponent("claude/\(session).state"), encoding: .utf8) == "finished\n")
        #expect(try final.apply(patch: back.appendingPathComponent("changes.patch"), stamp: "s") == .applied(files: 1))
        #expect(try String(contentsOf: repo.deletingLastPathComponent().appendingPathComponent("app.txt"), encoding: .utf8) == "edited in the cloud\n")
        let local = try temporaryFolder().appendingPathComponent("\(session).jsonl")
        let sent = transcript + moreTurns
        try sent.write(to: local, atomically: true, encoding: .utf8)
        try TranscriptMerge.merge(cloud: Data(contentsOf: back.appendingPathComponent("claude/\(session).jsonl")),
                                  originalBytes: sent.utf8.count, into: local)
        #expect(try String(contentsOf: local, encoding: .utf8) == sent + "{\"type\":\"assistant\"}\n")

        // Cleanup wipes the remote transcript and staging archive once Mac confirms receipt.
        let cleanup = bash(CloudScripts.cleanup(handover: "rt", sessions: [session]), home: home)
        #expect(cleanup.status == 0)
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude/projects/\(folder)/\(session).jsonl").path))
        #expect(!FileManager.default.fileExists(atPath: CloudScripts.outArchive("rt")))
        // Nor does the log, which repeats the conversation.
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent(".whattheport").path).isEmpty)
    }

    /// A repository inside another, such as a worktree, moves there second.
    @Test func aRepositoryInsideAnotherComesHomeOnItsOwn() throws {
        let outer = try makeRepository()
        let inner = outer.appendingPathComponent("trees/fix")
        try FileManager.default.createDirectory(at: inner.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: makeRepository(), to: inner)
        let home = try temporaryFolder()
        let bin = home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try "#!/bin/bash\n".write(to: bin.appendingPathComponent("claude"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("claude").path)

        func move(_ id: String, _ remoteRoot: String, _ snapshot: ProjectSnapshot) throws -> URL {
            let inbox = URL(fileURLWithPath: CloudScripts.inbox(id))
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            try snapshot.archive().write(to: inbox.appendingPathComponent("project.tar.gz"))
            let setup = bash(CloudScripts.setup(handover: id, root: remoteRoot, branch: "main", sessions: []), home: home)
            #expect(setup.status == 0, "\(setup.output)")
            return URL(fileURLWithPath: try #require(setup.output.split(separator: "\n").last.map(String.init)))
        }
        func bringBack(_ id: String, _ project: URL, _ snapshot: ProjectSnapshot) throws -> ProjectSnapshot.Outcome {
            let collect = bash(CloudScripts.collect(handover: id, project: project.path, sessions: []), home: home)
            #expect(collect.status == 0, "\(collect.output)")
            let archive = URL(fileURLWithPath: CloudScripts.outArchive(id))
            defer { try? FileManager.default.removeItem(at: archive) }
            let back = try temporaryFolder()
            try Tar.extract(Data(contentsOf: archive), into: back)
            return try snapshot.apply(patch: back.appendingPathComponent("changes.patch"), stamp: id)
        }

        let outerID = "outer-\(UUID().uuidString)", innerID = "inner-\(UUID().uuidString)"
        let outerSnapshot = try ProjectSnapshot.take(root: ProjectSnapshot.root(of: outer.path), id: outerID)
        let innerSnapshot = try ProjectSnapshot.take(root: ProjectSnapshot.root(of: inner.path), id: innerID)
        let there = try move(outerID, "/nonexistent-whattheport/projects/app", outerSnapshot)
        try "outer edit\n".write(to: there.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
        let innerThere = try move(innerID, "/nonexistent-whattheport/projects/app/trees/fix", innerSnapshot)
        #expect(try String(contentsOf: there.appendingPathComponent("app.txt"), encoding: .utf8) == "outer edit\n", "Moving the inner one leaves the outer's work alone")
        try "inner edit\n".write(to: innerThere.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)

        #expect(try bringBack(outerID, there, outerSnapshot) == .applied(files: 1))
        #expect(try String(contentsOf: outer.appendingPathComponent("app.txt"), encoding: .utf8) == "outer edit\n")
        #expect(try String(contentsOf: inner.appendingPathComponent("app.txt"), encoding: .utf8) == "original\n")
        #expect(try bringBack(innerID, innerThere, innerSnapshot) == .applied(files: 1))
        #expect(try String(contentsOf: inner.appendingPathComponent("app.txt"), encoding: .utf8) == "inner edit\n")
    }

    @Test func readsHowFarClaudeGotInTheCloud() throws {
        let home = try temporaryFolder()
        let state = home.appendingPathComponent(".whattheport")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        func write(_ text: String, _ name: String) throws {
            try text.write(to: state.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        // Claude still running.
        let claude = home.appendingPathComponent("claude")
        try "#!/bin/bash\nsleep 20\n".write(to: claude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        let process = Process()
        process.executableURL = claude
        try process.run()
        // Another program that got Claude's old process id after a restart.
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["20"]
        try other.run()
        defer { process.terminate(); other.terminate() }
        try write("\(process.processIdentifier)\n", "running.pid")
        try write("\(other.processIdentifier)\n", "reused.pid")
        try write("0\n", "done.exit")
        try write("1\n", "broke.exit")
        try write("999999\n", "killed.pid")

        let output = bash(CloudScripts.progress(sessions: ["running", "reused", "done", "broke", "killed", "bad;id"]), home: home).output
        #expect(output == "running working\nreused stopped\ndone finished\nbroke stopped\nkilled stopped\n")
        // Cleaning up and collecting stop Claude, never whatever has its old process id.
        #expect(bash(CloudScripts.cleanup(handover: "h", sessions: ["running", "reused"]), home: home).status == 0)
        process.waitUntilExit()
        #expect(other.isRunning)
        #expect(CloudHandoverCenter.endings(in: output) == ["reused": .stopped, "done": .finished, "broke": .stopped, "killed": .stopped])
    }

    @Test func aProjectNeverReplacesOneAlreadyInTheCloud() {
        let there = ["/Users/me/code/app/.claude/worktrees/fix"]
        #expect(CloudHandoverCenter.wouldReplace(there, with: there[0]))
        // Unpacking the outer repository would empty the folder the worktree is in.
        #expect(CloudHandoverCenter.wouldReplace(there, with: "/Users/me/code/app"))
        #expect(!CloudHandoverCenter.wouldReplace(there, with: "/Users/me/code/app2"))
        #expect(!CloudHandoverCenter.wouldReplace(there, with: "/Users/me/code/app/.claude/worktrees/fix-2"))
    }

    /// Two projects moved by hand, one at a time, then the lid and a relaunch.
    @Test @MainActor func movesAndReturnsProjectsOneAtATime() async throws {
        let cloud = FakeCloud()
        let dir = try temporaryFolder()
        let first = try ProjectSnapshot.root(of: makeRepository().path), second = try ProjectSnapshot.root(of: makeRepository().path)
        let third = try ProjectSnapshot.root(of: makeRepository().path)
        let transcript = dir.appendingPathComponent("t.jsonl")
        try "{\"type\":\"user\"}\n".write(to: transcript, atomically: true, encoding: .utf8)
        final class Mac { var live: [LiveClaudeSession] = []; var announced: [Bool] = []; var lidEnabled = false }
        let mac = Mac()
        func session(_ id: String, _ root: String) -> LiveClaudeSession {
            LiveClaudeSession(pid: 1, sessionID: id, directory: root, busy: true, harness: .conductor, name: id)
        }
        mac.live = [session("a", first), session("b", second)]
        let env = CloudEnvironment(
            stateURL: dir.appendingPathComponent("state.json"), isEnabled: { mac.lidEnabled }, providerKind: { .vercel },
            makeProvider: { _ in cloud }, claudeToken: { "token" }, tokenProblem: { nil }, candidates: { mac.live },
            transcriptFor: { _, _ in transcript }, terminateLocal: { _ in }, reopen: { _, _, _, _ in }, playCue: { _ in }, recordUsage: {},
            announceHandover: { _, _, byHand in mac.announced.append(byHand) }, announceBlocked: { _ in }, announceNote: { _ in },
            announceReturnFailed: { _, _ in }, rejectToken: {}, retryDelay: { _ in }, shouldReopen: { false }
        )
        let center = CloudHandoverCenter(environment: env, observeLid: false)

        // The lid does nothing while it's off in Settings, but the button works.
        center.handOver(reason: .lidClosing)
        #expect(!center.isMovingWork)
        center.handOver(reason: .manual, roots: [first])
        #expect(center.isMoving(first) && !center.isMoving(second))
        // Pressed while the first is still moving: it goes next.
        center.handOver(reason: .manual, roots: [second])
        #expect(center.isWaitingToMove(second))
        await center.waitForIdle()
        #expect(center.handovers.map(\.snapshot.root) == [first, second])
        #expect(center.handovers.allSatisfy { $0.state == .inCloud && $0.byHand == true })
        #expect(mac.announced == [true, true])
        #expect(cloud.stops == 0)
        #expect(!center.isHandingOver, "Work left in the cloud by hand doesn't hold up an update")

        // A second session in the same project can't move over the first.
        mac.live = [session("a2", first)]
        center.handOver(reason: .manual, roots: [first])
        await center.waitForIdle()
        #expect(center.handovers.count == 2)
        #expect(center.problem != nil)
        center.dismissProblem()

        // Closing the lid takes what's left; opening it brings back only that.
        mac.lidEnabled = true
        mac.live = [session("c", third)]
        center.handOver(reason: .lidClosing)
        await center.waitForIdle()
        #expect(center.handovers.map(\.snapshot.root) == [first, second, third])
        #expect(center.isHandingOver)
        center.lidOpened()
        await center.waitForIdle()
        #expect(center.handovers.map(\.snapshot.root) == [first, second])
        #expect(cloud.stops == 0, "Two projects are still working on that machine")

        // A relaunch leaves them there too.
        mac.live = []
        let relaunched = CloudHandoverCenter(environment: env, observeLid: false)
        relaunched.lidOpened()
        #expect(!relaunched.isMovingWork && relaunched.handovers.count == 2)

        // One finishes, then the other: only then does the machine stop, once.
        cloud.progress = "a finished\nb working\n"
        await relaunched.checkProgress()
        #expect(relaunched.handovers.map(\.hasEnded) == [true, false])
        #expect(cloud.stops == 0)
        cloud.progress = "b stopped\n"
        cloud.failsToStop = true
        await relaunched.checkProgress()
        #expect(relaunched.handovers.flatMap(\.sessions).map(\.ending) == [.finished, .stopped])
        #expect(cloud.stops == 0)
        cloud.failsToStop = false
        await relaunched.checkProgress()
        #expect(cloud.stops == 1, "A stop that failed is tried again, or the machine stays billed")
        await relaunched.checkProgress()
        #expect(cloud.stops == 1, "Nothing left to ask about")
        // Quitting before the stop went through mustn't leave it running either.
        await CloudHandoverCenter(environment: env, observeLid: false).checkProgress()
        #expect(cloud.stops == 2)

        // Bring back the second, then the first while it's still on its way.
        let ids = relaunched.handovers.map(\.id)
        relaunched.bringBack([ids[1]])
        relaunched.bringBack([ids[0]])
        #expect(relaunched.isWaitingToReturn(relaunched.handovers[0]))
        await relaunched.waitForIdle()
        #expect(relaunched.handovers.isEmpty && relaunched.phase == .idle)
    }

    @Test @MainActor func theLidTakesTheRestWhileAChosenProjectIsMoving() async throws {
        let cloud = FakeCloud()
        let dir = try temporaryFolder()
        let first = try ProjectSnapshot.root(of: makeRepository().path), second = try ProjectSnapshot.root(of: makeRepository().path)
        let transcript = dir.appendingPathComponent("t.jsonl")
        try "{}\n".write(to: transcript, atomically: true, encoding: .utf8)
        let live = [("a", first), ("b", second)].map { LiveClaudeSession(pid: 1, sessionID: $0.0, directory: $0.1, busy: true, harness: .conductor, name: nil) }
        let center = CloudHandoverCenter(environment: CloudEnvironment(
            stateURL: dir.appendingPathComponent("state.json"), isEnabled: { true }, providerKind: { .vercel },
            makeProvider: { _ in cloud }, claudeToken: { "token" }, tokenProblem: { nil }, candidates: { live },
            transcriptFor: { _, _ in transcript }, terminateLocal: { _ in }, reopen: { _, _, _, _ in }, playCue: { _ in }, recordUsage: {},
            announceHandover: { _, _, _ in }, announceBlocked: { _ in }, announceNote: { _ in },
            announceReturnFailed: { _, _ in }, rejectToken: {}, retryDelay: { _ in }, shouldReopen: { false }), observeLid: false)
        center.handOver(reason: .manual, roots: [first])
        var slept = false
        center.handOver(reason: .sleeping) {
            // macOS may sleep only once both are there.
            #expect(center.handovers.filter { $0.state == .inCloud }.count == 2)
            slept = true
        }
        await center.waitForIdle()
        #expect(slept)
        #expect(center.handovers.map(\.returnsWithLid) == [false, true])
    }

    @Test func cloudScriptsQuoteSubpathWithShellMetacharactersAndEnforceGuardrails() {
        let evilSubpath = "apps/$lib/$(touch /tmp/pwned)"
        let setup = CloudScripts.setup(handover: "h1", root: "/Users/me/repo", branch: "main", sessions: [("sess-1", evilSubpath)])
        // Must be single-quoted, never inside double quotes where $(...) expands.
        #expect(setup.contains("'\(evilSubpath)'"))
        #expect(!setup.contains("\"$P/\(evilSubpath)\""))

        let run = CloudScripts.run(handover: "h1", session: "sess-1", directory: "/Users/me/repo")
        #expect(!run.contains("--max-turns"))
        #expect(run.contains("--max-budget-usd \(CloudScripts.defaultMaxBudgetUSD)"))
        #expect(run.contains("rm -f \"$TOKEN_FILE\""))

        // Reject malformed session IDs containing shell injection or path traversal.
        let badJSON = Data(#"{"pid":42,"sessionId":"../evil;id","cwd":"/tmp","status":"busy","entrypoint":"cli"}"#.utf8)
        #expect(LiveAgentSessions.parse(badJSON, isAlive: { _ in true }, harness: { _, _ in .terminal }) == nil)
    }

    @Test @MainActor func cloudHandoverCenterRecoversReturningStateRetriesTransientErrorsAndStopsOnFailure() async throws {
        final class FakeProvider: CloudProvider, @unchecked Sendable {
            let kind = CloudProviderKind.vercel
            private let lock = NSLock()
            var wakeCalls: [Bool] = []
            var stopCount = 0
            var cleanupRan = false
            var failStart = false
            var failCleanup = false
            var failWakeOnce = false

            func verify() async throws {}
            func wake(existing: CloudMachine?, name: String, allowCreate: Bool) async throws -> CloudMachine {
                let shouldFail: Bool = lock.withLock {
                    wakeCalls.append(allowCreate)
                    if failWakeOnce { failWakeOnce = false; return true }
                    return false
                }
                if shouldFail { throw CloudError.transient("wifi reconnecting") }
                return existing ?? CloudMachine(provider: .vercel, id: "vm-1")
            }
            func run(_ script: String, on machine: CloudMachine, timeout: Int) async throws -> CloudCommandResult {
                if script.contains("token-") && script.contains("rm -rf") && !script.contains("git diff") {
                    if lock.withLock({ failCleanup }) { throw CloudError.transient("offline during cleanup") }
                    lock.withLock { cleanupRan = true }
                    return CloudCommandResult(exitCode: 0, stdout: "", output: "")
                }
                if script.contains("git diff --cached") {
                    return CloudCommandResult(exitCode: 0, stdout: "", output: "")
                }
                return CloudCommandResult(exitCode: 0, stdout: "/remote/repo\n", output: "/remote/repo\n")
            }
            func start(_ script: String, on machine: CloudMachine) async throws -> String {
                if lock.withLock({ failStart }) { throw CloudError.commandFailed("start boom") }
                return "1234"
            }
            func isRunning(_ handle: String, on machine: CloudMachine) async throws -> Bool { false }
            func upload(archive: Data, into directory: String, on machine: CloudMachine) async throws {}
            func download(_ path: String, from machine: CloudMachine) async throws -> Data {
                let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("wtp-fake-dl-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: dir.appendingPathComponent("claude"), withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: dir) }
                try Data().write(to: dir.appendingPathComponent("changes.patch"))
                return try Tar.create(from: dir)
            }
            func stop(_ machine: CloudMachine) async throws { lock.withLock { stopCount += 1 } }
            func snapshot() -> (wakeCalls: [Bool], stopCount: Int, cleanupRan: Bool) {
                lock.withLock { (wakeCalls, stopCount, cleanupRan) }
            }
        }

        let dir = try temporaryFolder()
        let repo = try makeRepository()
        let transcript = dir.appendingPathComponent("s1.jsonl")
        try "{\"type\":\"user\"}\n".write(to: transcript, atomically: true, encoding: .utf8)
        let stateFile = dir.appendingPathComponent("state.json")

        // 1) Start failure reopens local session, queues remote cleanup when offline, and stops the VM.
        let fake = FakeProvider()
        fake.failStart = true
        fake.failCleanup = true
        var terminatedPids: [pid_t] = []
        var reopenedIDs: [String] = []
        let env = CloudEnvironment(
            stateURL: stateFile,
            isEnabled: { true },
            providerKind: { .vercel },
            makeProvider: { _ in fake },
            claudeToken: { "sk-ant-oat01-123456789012345678901234567890" },
            tokenProblem: { nil },
            candidates: { [LiveClaudeSession(pid: 999, sessionID: "s1", directory: repo.path, busy: true, harness: .terminal, name: "Work")] },
            transcriptFor: { _, _ in transcript },
            terminateLocal: { terminatedPids += $0 },
            reopen: { id, _, _, _ in reopenedIDs.append(id) },
            playCue: { _ in },
            recordUsage: {},
            announceHandover: { _, _, _ in },
            announceBlocked: { _ in },
            announceNote: { _ in },
            announceReturnFailed: { _, _ in },
            rejectToken: {},
            retryDelay: { _ in },
            shouldReopen: { false }
        )
        let center = CloudHandoverCenter(environment: env, observeLid: false)
        #expect(!center.isHandingOver)
        center.handOver(reason: .manual)
        #expect(center.isHandingOver, "An update must wait while work is leaving")
        await center.waitForIdle()
        #expect(!center.isHandingOver)
        #expect(terminatedPids == [999])
        #expect(reopenedIDs == ["s1"], "Failed handover must reopen terminated session")
        #expect(center.pendingCleanups.count == 1, "Failed remote cleanup must be queued and persisted for retry")
        let snap1 = fake.snapshot()
        #expect(!snap1.cleanupRan)
        #expect(snap1.stopCount == 1, "Failed handover must stop the idle VM")

        // Relaunch drains queued cleanups once connectivity returns, without creating a new VM.
        let fakeDrain = FakeProvider()
        var envDrain = env
        envDrain.makeProvider = { _ in fakeDrain }
        let relaunched = CloudHandoverCenter(environment: envDrain, observeLid: false)
        #expect(relaunched.pendingCleanups.count == 1)
        await relaunched.drainPendingCleanups()
        #expect(relaunched.pendingCleanups.isEmpty)
        let snapDrain = fakeDrain.snapshot()
        #expect(snapDrain.wakeCalls == [false], "Queued cleanup must never create a blank VM")
        #expect(snapDrain.cleanupRan && snapDrain.stopCount == 1)

        // 2) Crash recovery from persisted `.returning` state + retry on transient wake error + allowCreate=false.
        let snapshot = try ProjectSnapshot.take(root: try ProjectSnapshot.root(of: repo.path), id: "crash1")
        let stuck = Handover(
            id: "crash1", startedAt: Date(), machine: CloudMachine(provider: .vercel, id: "vm-1"),
            snapshot: snapshot, remoteRoot: "/remote/repo",
            sessions: [.init(id: "s1", title: nil, directory: repo.path, subpath: "", transcript: transcript.path, transcriptBytes: 16, handle: "1", harness: .terminal)],
            state: .returning, error: nil
        )
        let savedPayload = try JSONEncoder().encode(["machines": ["vercel": CloudMachine(provider: .vercel, id: "vm-1")]] as [String: [String: CloudMachine]])
        _ = savedPayload
        struct Persisted: Encodable { var machines: [String: CloudMachine]; var handovers: [Handover] }
        try JSONEncoder().encode(Persisted(machines: ["vercel": CloudMachine(provider: .vercel, id: "vm-1")], handovers: [stuck])).write(to: stateFile)

        let fake2 = FakeProvider()
        fake2.failWakeOnce = true
        var env2 = env
        env2.makeProvider = { _ in fake2 }
        let recovered = CloudHandoverCenter(environment: env2, observeLid: false)
        #expect(recovered.phase == .inCloud)
        #expect(recovered.handovers.first?.state == .inCloud, "Persisted .returning state must recover to .inCloud on relaunch")
        #expect(!recovered.isMovingWork)
        #expect(recovered.isHandingOver, "Relaunching would bring work in the cloud back early")
        recovered.bringBack()
        #expect(recovered.isMovingWork && recovered.isHandingOver)
        await recovered.waitForIdle()
        #expect(recovered.handovers.isEmpty)
        #expect(!recovered.isHandingOver)
        #expect(recovered.phase == .idle)
        let snap2 = fake2.snapshot()
        #expect(snap2.wakeCalls == [false, false], "Return must retry transient errors and never allowCreate a blank VM")
        #expect(snap2.cleanupRan && snap2.stopCount == 1)
    }

    /// A Claude still working when the lid opens is stopped and marked so,
    /// and one that failed isn't taken for finished.
    @Test func collectTellsWorkingFromFinished() throws {
        let home = try temporaryFolder()
        let project = try temporaryFolder()
        _ = Git.run(["init", "-q"], in: project.path)
        _ = Git.run(["commit", "-q", "--allow-empty", "-m", "base"], in: project.path, environment: Git.identity)
        _ = Git.run(["tag", "whattheport-base"], in: project.path)
        let state = home.appendingPathComponent(".whattheport")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let claude = home.appendingPathComponent("claude")
        try "#!/bin/bash\nsleep 30\n".write(to: claude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        let sleeper = Process()
        sleeper.executableURL = claude
        try sleeper.run()
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["30"]
        try other.run()
        defer {
            if sleeper.isRunning { sleeper.terminate() }
            if other.isRunning { other.terminate() }
        }
        try "\(sleeper.processIdentifier)\n".write(to: state.appendingPathComponent("busy.pid"), atomically: true, encoding: .utf8)
        try "\(other.processIdentifier)\n".write(to: state.appendingPathComponent("reused.pid"), atomically: true, encoding: .utf8)
        try "1\n".write(to: state.appendingPathComponent("failed.exit"), atomically: true, encoding: .utf8)

        let collect = bash(CloudScripts.collect(handover: "st", project: project.path, sessions: ["busy", "reused", "failed", "never"]), home: home)
        #expect(collect.status == 0, "\(collect.output)")
        let archive = try Data(contentsOf: URL(fileURLWithPath: CloudScripts.outArchive("st")))
        try? FileManager.default.removeItem(atPath: CloudScripts.outArchive("st"))
        let back = try temporaryFolder()
        try Tar.extract(archive, into: back)
        #expect(try String(contentsOf: back.appendingPathComponent("claude/busy.state"), encoding: .utf8) == "working\n")
        #expect(try String(contentsOf: back.appendingPathComponent("claude/reused.state"), encoding: .utf8) == "stopped\n")
        #expect(try String(contentsOf: back.appendingPathComponent("claude/failed.state"), encoding: .utf8) == "stopped\n")
        #expect(try String(contentsOf: back.appendingPathComponent("claude/never.state"), encoding: .utf8) == "unstarted\n")
        sleeper.waitUntilExit()
        #expect(sleeper.terminationReason == .uncaughtSignal)
        #expect(other.isRunning, "A recycled PID that isn't Claude must never be signalled")
    }

    /// The lid opened before Claude got going there: it must not start once
    /// its conversation has been collected.
    @Test func collectingFirstStopsALateStart() throws {
        let home = try temporaryFolder()
        let bin = home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try "#!/bin/bash\ntouch \"$HOME/started\"\n".write(to: bin.appendingPathComponent("claude"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("claude").path)
        let late = bash(CloudScripts.run(handover: "late", session: "s", directory: home.path), home: home)
        #expect(late.status == 1)
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("started").path))
    }

    @Test func returnPromptCarriesOnOrAsksForAnUpdate() {
        let working = CloudScripts.returnPrompt(state: .working, outcome: .applied(files: 2))
        #expect(working.contains("Carry on with the task here"))
        #expect(working.contains("uncommitted changes"))
        let finished = CloudScripts.returnPrompt(state: .finished, outcome: .branch(name: "wtp/cloud-main-20261204-0900", files: 1))
        #expect(finished.contains("tell me what you did"))
        #expect(finished.contains("wtp/cloud-main-20261204-0900"))
        #expect(!finished.contains("Carry on"))
        #expect(CloudScripts.returnPrompt(state: .stopped, outcome: .unchanged).contains("No files changed"))
    }

    // MARK: - Helpers

    /// A cloud computer where every command works.
    private final class FakeCloud: CloudProvider, @unchecked Sendable {
        let kind = CloudProviderKind.vercel
        private let lock = NSLock()
        private var stopCount = 0
        private var progressText = ""
        private var stopFails = false
        var stops: Int { lock.withLock { stopCount } }
        var failsToStop: Bool {
            get { lock.withLock { stopFails } }
            set { lock.withLock { stopFails = newValue } }
        }
        var progress: String {
            get { lock.withLock { progressText } }
            set { lock.withLock { progressText = newValue } }
        }

        func verify() async throws {}
        func wake(existing: CloudMachine?, name: String, allowCreate: Bool) async throws -> CloudMachine {
            existing ?? CloudMachine(provider: .vercel, id: "vm-1")
        }
        func run(_ script: String, on machine: CloudMachine, timeout: Int) async throws -> CloudCommandResult {
            let output = script.contains("state()") ? progress : "/remote/repo\n"
            return CloudCommandResult(exitCode: 0, stdout: output, output: output)
        }
        func start(_ script: String, on machine: CloudMachine) async throws -> String { "1" }
        func isRunning(_ handle: String, on machine: CloudMachine) async throws -> Bool { false }
        func upload(archive: Data, into directory: String, on machine: CloudMachine) async throws {}
        func download(_ path: String, from machine: CloudMachine) async throws -> Data {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wtp-fake-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("claude"), withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            try Data().write(to: folder.appendingPathComponent("changes.patch"))
            return try Tar.create(from: folder)
        }
        func stop(_ machine: CloudMachine) async throws {
            if failsToStop { throw CloudError.commandFailed("offline") }
            lock.withLock { stopCount += 1 }
        }
    }

    func temporaryFolder() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
            .appendingPathComponent("wtp-cloud-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A repository on `main` with app.txt committed and .env ignored. Returns
    /// the repository, or `subfolder` inside it.
    func makeRepository(subfolder: String? = nil) throws -> URL {
        let repo = try temporaryFolder()
        _ = Git.run(["init", "-q", "-b", "main"], in: repo.path)
        try "original\n".write(to: repo.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
        try ".env\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        if let subfolder {
            try FileManager.default.createDirectory(at: repo.appendingPathComponent(subfolder), withIntermediateDirectories: true)
            try "page\n".write(to: repo.appendingPathComponent("\(subfolder)/index.html"), atomically: true, encoding: .utf8)
        }
        _ = Git.run(["add", "-A"], in: repo.path)
        _ = Git.run(["commit", "-q", "-m", "first"], in: repo.path, environment: Git.identity)
        return subfolder.map { repo.appendingPathComponent($0) } ?? repo
    }

    /// What the cloud would send back after `change` edits the snapshot.
    private func cloudPatch(from snapshot: ProjectSnapshot, change: (URL) throws -> Void) throws -> URL {
        let folder = try temporaryFolder()
        try Tar.extract(snapshot.archive(), into: folder)
        _ = Git.run(["init", "-q"], in: folder.path)
        _ = Git.run(["add", "-A"], in: folder.path)
        _ = Git.run(["commit", "-q", "-m", "base"], in: folder.path, environment: Git.identity)
        try change(folder)
        _ = Git.run(["add", "-A"], in: folder.path)
        let diff = Git.runData(["diff", "--cached", "--binary", "HEAD"], in: folder.path)
        let patch = try temporaryFolder().appendingPathComponent("changes.patch")
        try diff.data.write(to: patch)
        return patch
    }

    func bash(_ script: String, home: URL) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        // Refuse sudo, like a cloud computer that doesn't allow it.
        process.arguments = ["-c", "sudo() { return 1; }\nexport -f sudo\n" + script]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try? process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    @Test func bothChimesAreBundledAndPlayable() throws {
        for kind in CloudCue.Kind.allCases {
            let url = try #require(kind.url, "\(kind.rawValue).wav is missing from the bundle")
            let sound = try #require(NSSound(contentsOf: url, byReference: true))
            #expect(sound.duration > 0.5 && sound.duration < 2)
        }
    }

    @Test func aSessionRunningACommandStillCountsAsWorking() throws {
        // A shell started now, as a command Claude runs would be.
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-c", "sleep 5"]
        let before = Date()
        try shell.run()
        defer { shell.terminate() }
        let me = getpid()
        #expect(LiveAgentSessions.isRunningCommand(me, startedAfter: before.addingTimeInterval(-3)))
        // A shell from long before the session went idle is a server left running, not a command.
        #expect(!LiveAgentSessions.isRunningCommand(me, startedAfter: before.addingTimeInterval(60)))
        #expect(LiveAgentSessions.isShell("/bin/zsh") && LiveAgentSessions.isShell("/opt/homebrew/bin/bash"))
        #expect(!LiveAgentSessions.isShell("/opt/homebrew/bin/node"))
        let json = Data(#"{"pid":1,"sessionId":"a","cwd":"/x","status":"idle","statusUpdatedAt":1796229865421}"#.utf8)
        let parsed = try #require(LiveAgentSessions.parse(json, isAlive: { _ in true }, harness: { _, _ in .terminal }))
        #expect(parsed.statusSince == Date(timeIntervalSince1970: 1796229865.421))
    }

    @Test func onlyAClaudeTokenIsSaved() {
        #expect(CloudSetup.isClaudeToken("sk-ant-oat01-AbCdEf_123-xyzXYZ0987654321abcdef"))
        #expect(!CloudSetup.isClaudeToken(""))
        #expect(!CloudSetup.isClaudeToken("not-a-token"))
        #expect(!CloudSetup.isClaudeToken("sk-ant-oat01-has a space in it somewhere"))
    }
}
