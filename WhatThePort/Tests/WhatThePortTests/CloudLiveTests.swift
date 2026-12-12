import Foundation
import Testing
@testable import WhatThePort

/// A whole hand-over against a real Vercel Sandbox through the Vercel CLI,
/// minus Claude itself (that needs a `claude setup-token` token): a script
/// stands in for it. Runs only with `WTP_LIVE_VERCEL=1`, costs a few cents,
/// and removes its sandbox at the end.
struct CloudLiveTests {
    static let enabled = ProcessInfo.processInfo.environment["WTP_LIVE_VERCEL"] == "1"

    @Test(.enabled(if: enabled)) func handsOverAndBackThroughTheVercelCLI() async throws {
        let cli = try #require(VercelCLI.find(), "Vercel CLI not found")
        let provider = VercelCLIProvider(cli: cli)
        try await provider.verify()
        let name = "whattheport-livetest-\(UUID().uuidString.prefix(6).lowercased())"
        defer { _ = try? cliRemove(cli, name) }

        // Mac side: a repository with a change in progress and a conversation.
        let repo = try temporaryRepository()
        try "work in progress\n".write(to: repo.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
        let root = try ProjectSnapshot.root(of: repo.path)
        let snapshot = try ProjectSnapshot.take(root: root, id: "live")
        let session = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let transcript = "{\"type\":\"user\"}\n"

        let staging = try temporaryFolder()
        try FileManager.default.createDirectory(at: staging.appendingPathComponent("claude"), withIntermediateDirectories: true)
        try snapshot.archive().write(to: staging.appendingPathComponent("project.tar.gz"))
        try transcript.write(to: staging.appendingPathComponent("claude/\(session).jsonl"), atomically: true, encoding: .utf8)
        try "not-a-real-token".write(to: staging.appendingPathComponent("token"), atomically: true, encoding: .utf8)
        let bundle = try Tar.create(from: staging)

        // Going out.
        var clock = Date()
        let machine = try await provider.wake(existing: nil, name: name)
        print("wake (create): \(Date().timeIntervalSince(clock))s")
        clock = Date()
        try await provider.upload(archive: bundle, into: CloudScripts.inbox("live"), on: machine)
        let setup = try await provider.run(CloudScripts.setup(handover: "live", root: root, branch: snapshot.branch,
                                                              sessions: [(session, "")]), on: machine, timeout: 300)
        print("upload + setup: \(Date().timeIntervalSince(clock))s")
        #expect(setup.succeeded, "\(setup.output)")
        let remoteRoot = try #require(setup.stdout.split(separator: "\n").last.map(String.init))
        #expect(remoteRoot == root, "sudo lets the project keep the Mac's path")

        // A stand-in `claude`, ahead of the real one on PATH: it does its edits,
        // adds a turn, then keeps "working" until collect stops it.
        let fake = """
        #!/bin/bash
        [ "$CLAUDE_CODE_OAUTH_TOKEN" = not-a-real-token ] || exit 9
        echo "edited in the Vercel sandbox" > app.txt
        echo "new" > cloud.txt
        T=$(find "$HOME/.claude/projects" -name '\(session).jsonl' -print -quit)
        echo '{"type":"assistant"}' >> "$T"
        trap 'echo interrupted >> "$T.signal"; exit 130' INT
        sleep 600 & wait
        """
        let installed = try await provider.run("mkdir -p $HOME/.local/bin && printf %s \(Shell.quote(fake)) > $HOME/.local/bin/claude && chmod +x $HOME/.local/bin/claude",
                                               on: machine, timeout: 60)
        #expect(installed.succeeded, "\(installed.output)")
        let handle = try await provider.start(CloudScripts.run(handover: "live", session: session, directory: remoteRoot), on: machine)
        try await Task.sleep(for: .seconds(5))
        #expect(try await provider.isRunning(handle, on: machine), "Claude keeps working after the exec that started it")

        let progress = CloudScripts.progress(sessions: [session])
        #expect(try await provider.run(progress, on: machine, timeout: 60).stdout == "\(session) working\n")

        // Lid opens while Claude is still working.
        clock = Date()
        let awake = machine
        let collect = try await provider.run(CloudScripts.collect(handover: "live", project: remoteRoot, sessions: [session]),
                                             on: awake, timeout: 300)
        #expect(collect.succeeded, "\(collect.output)")
        #expect(try await !provider.isRunning(handle, on: machine), "collect stopped Claude")
        let interrupted = try await provider.run("cat $HOME/.whattheport/\(session).exit; ls /tmp/*.signal $HOME/.claude/projects/*/*.signal 2>/dev/null | wc -l",
                                                 on: machine, timeout: 30)
        print("after collect: \(interrupted.stdout.replacingOccurrences(of: "\n", with: " "))")
        // 130: stopped by Ctrl-C, which Claude handles by closing its turn. 137 would mean it had to be killed.
        #expect(interrupted.stdout.split(separator: "\n").map(String.init) == ["130", "1"])
        let archive = try await provider.download(CloudScripts.outArchive("live"), from: awake)
        print("collect + download: \(Date().timeIntervalSince(clock))s, \(archive.count) bytes")

        let back = try temporaryFolder()
        try Tar.extract(archive, into: back)
        #expect(try snapshot.apply(patch: back.appendingPathComponent("changes.patch"), stamp: "live") == .applied(files: 2))
        #expect(try String(contentsOf: repo.appendingPathComponent("app.txt"), encoding: .utf8) == "edited in the Vercel sandbox\n")
        #expect(try String(contentsOf: repo.appendingPathComponent("cloud.txt"), encoding: .utf8) == "new\n")
        let cloudTranscript = try String(contentsOf: back.appendingPathComponent("claude/\(session).jsonl"), encoding: .utf8)
        #expect(cloudTranscript == transcript + "{\"type\":\"assistant\"}\n")

        // Lid closed again later: stop, then a command wakes it with its files.
        try await provider.stop(awake)
        clock = Date()
        _ = try await provider.wake(existing: machine, name: name)
        print("wake (resume): \(Date().timeIntervalSince(clock))s")

        #expect(try await provider.run(progress, on: machine, timeout: 60).stdout == "\(session) stopped\n")

        // The machine shut down under Claude: its process id is all that's left.
        _ = try await provider.run("echo 1 > $HOME/.whattheport/\(session).pid; rm $HOME/.whattheport/\(session).exit", on: machine, timeout: 60)
        #expect(try await provider.run(progress, on: machine, timeout: 60).stdout == "\(session) stopped\n")

        // Once the Mac has everything, the token and the cloud's copy of the conversation go.
        #expect(try await provider.run(CloudScripts.cleanup(handover: "live", sessions: [session]), on: machine, timeout: 60).succeeded)
        let leftovers = try await provider.run("ls $HOME/.whattheport; find $HOME/.claude/projects -name '\(session).jsonl'",
                                               on: awake, timeout: 60)
        #expect(leftovers.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        try await provider.stop(awake)
        // Stopping may be retried, so a stopped machine has to take it.
        try await provider.stop(awake)
    }

    private func cliRemove(_ cli: VercelCLI, _ name: String) throws {
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached {
            _ = try? await cli.run(["sandbox", "remove", name], timeout: 120)
            semaphore.signal()
        }
        semaphore.wait()
    }

    private func temporaryFolder() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("wtp-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func temporaryRepository() throws -> URL {
        let repo = try temporaryFolder()
        _ = Git.run(["init", "-q", "-b", "main"], in: repo.path)
        try "original\n".write(to: repo.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
        _ = Git.run(["add", "-A"], in: repo.path)
        _ = Git.run(["commit", "-q", "-m", "first"], in: repo.path, environment: Git.identity)
        return repo
    }
}
