import Foundation
import Testing
@testable import WhatThePort

/// A whole hand-over against a real Vercel Sandbox through the Vercel CLI,
/// driven by the app's own engine, minus Claude itself (that needs a
/// `claude setup-token` token): a script stands in for it. Runs only with
/// `WTP_LIVE_VERCEL=1`, costs a few cents, and removes its sandbox at the end.
struct CloudLiveTests {
    static let enabled = ProcessInfo.processInfo.environment["WTP_LIVE_VERCEL"] == "1"
    static let session = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

    /// The app's provider with a sandbox of its own, so a test never touches
    /// the one real hand-overs use, and the time each step took.
    private final class LiveSandbox: CloudProvider, @unchecked Sendable {
        let kind = CloudProviderKind.vercel
        let name: String
        private let provider: VercelCLIProvider
        private let claude: String
        var afterSetup: @Sendable () async -> Void = {}

        init(cli: VercelCLI, claude: String) {
            provider = VercelCLIProvider(cli: cli)
            name = "whattheport-livetest-\(UUID().uuidString.prefix(6).lowercased())"
            self.claude = claude
        }

        private func timed<T>(_ step: String, _ body: () async throws -> T) async throws -> T {
            let start = Date()
            defer { print(String(format: "  %@: %.1fs", step, Date().timeIntervalSince(start))) }
            return try await body()
        }

        func verify() async throws { try await provider.verify() }
        func wake(existing: CloudMachine?, name _: String, allowCreate: Bool) async throws -> CloudMachine {
            let machine = try await timed("wake") { try await provider.wake(existing: existing, name: name, allowCreate: allowCreate) }
            if existing == nil {
                let installed = try await provider.run("mkdir -p $HOME/.local/bin && printf %s \(Shell.quote(claude)) > $HOME/.local/bin/claude && chmod +x $HOME/.local/bin/claude",
                                                       on: machine, timeout: 60)
                #expect(installed.succeeded, "\(installed.output)")
            }
            return machine
        }
        func run(_ script: String, on machine: CloudMachine, timeout: Int) async throws -> CloudCommandResult {
            try await timed(script.contains("git diff --cached") ? "collect" : "command") { try await provider.run(script, on: machine, timeout: timeout) }
        }
        func start(_ script: String, on machine: CloudMachine) async throws -> String { try await timed("start Claude") { try await provider.start(script, on: machine) } }
        func isRunning(_ handle: String, on machine: CloudMachine) async throws -> Bool { try await provider.isRunning(handle, on: machine) }
        func upload(archive: Data, into directory: String, on machine: CloudMachine) async throws {
            try await timed("upload \(archive.count / 1024) KB") { try await provider.upload(archive: archive, into: directory, on: machine) }
        }
        func upload(archive: Data, into directory: String, then script: String, on machine: CloudMachine, timeout: Int) async throws -> CloudCommandResult {
            let isSetup = script.contains("git init -q")
            let result = try await timed("upload \(archive.count / 1024) KB + \(isSetup ? "setup" : "finish")") {
                try await provider.upload(archive: archive, into: directory, then: script, on: machine, timeout: timeout)
            }
            if isSetup { await afterSetup() }
            return result
        }
        func download(_ path: String, from machine: CloudMachine) async throws -> Data { try await timed("download") { try await provider.download(path, from: machine) } }
        func stop(_ machine: CloudMachine) async throws { try await timed("stop") { try await provider.stop(machine) } }
    }

    @Test(.enabled(if: enabled)) @MainActor func handsOverAndBackThroughTheVercelCLI() async throws {
        let cli = try #require(VercelCLI.find(), "Vercel CLI not found")
        let session = Self.session
        // It does its edits, adds a turn, then keeps "working" until collect stops it.
        let cloud = LiveSandbox(cli: cli, claude: """
        #!/bin/bash
        [ "$CLAUDE_CODE_OAUTH_TOKEN" = not-a-real-token ] || exit 9
        echo "edited in the Vercel sandbox" >> app.txt
        echo "new" > cloud.txt
        T=$(find "$HOME/.claude/projects" -name '\(session).jsonl' -print -quit)
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Added cloud.txt."}]}}' >> "$T"
        trap 'echo interrupted > "$HOME/signal"; exit 130' INT
        sleep 600 & wait
        """)
        try await cloud.verify()
        defer { _ = try? cliRemove(cli, cloud.name) }

        // Mac side: a repository with a change in progress, 10 MB that doesn't compress, and a conversation.
        let repo = try temporaryRepository()
        try "work in progress\n".write(to: repo.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
        var noise = Data(count: 10 * 1024 * 1024)
        noise.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
        try noise.write(to: repo.appendingPathComponent("image.bin"))
        let folder = try temporaryFolder()
        let transcript = folder.appendingPathComponent("\(session).jsonl")
        try "{\"type\":\"user\"}\n".write(to: transcript, atomically: true, encoding: .utf8)
        cloud.afterSetup = {
            // Claude carries on here while the project copies.
            try? "more work\n".write(to: repo.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
        }

        var stoppedAt: Date?
        var notes: [CloudNote] = []
        var problems: [String] = []
        let center = CloudHandoverCenter(environment: CloudEnvironment(
            stateURL: folder.appendingPathComponent("state.json"), isEnabled: { true }, providerKind: { .vercel }, makeProvider: { _ in cloud },
            claudeToken: { "not-a-real-token" }, tokenProblem: { nil },
            candidates: { [LiveClaudeSession(pid: 999, sessionID: session, directory: repo.path, busy: true, harness: .conductor, name: "x")] },
            transcriptFor: { _, _ in transcript }, terminateLocal: { _ in stoppedAt = Date() }, reopen: { _, _, _, _ in },
            playCue: { _ in }, recordUsage: {}, announceHandover: { _, _, _ in }, announceBlocked: { problems.append($0) },
            announceNote: { notes.append($0) }, announceReturnFailed: { problems.append($1) }, rejectToken: {},
            retryDelay: { try? await Task.sleep(for: .seconds($0)) }, shouldReopen: { true }
        ), observeLid: false)

        print("Lid closes")
        var clock = Date()
        center.handOver(reason: .lidClosing)
        await center.waitForIdle()
        print(String(format: "  total %.1fs", Date().timeIntervalSince(clock)))
        let switchOver = try #require(stoppedAt, "\(problems)").distance(to: Date())
        // Not checked: it depends on the network and how busy the Mac is. `switchOverTime` should cover a usual run.
        print(String(format: "  Claude stopped for %.1fs", switchOver))
        let handover = try #require(center.handovers.first, "\(problems) \(notes)")
        #expect(handover.remoteRoot == handover.snapshot.root, "sudo lets the project keep the Mac's path")
        let machine = try #require(handover.machine)
        let handle = try #require(handover.sessions.first?.handle)
        try await Task.sleep(for: .seconds(5))
        #expect(try await cloud.isRunning(handle, on: machine), "Claude keeps working after the exec that started it")

        let progress = CloudScripts.progress(sessions: [session])
        #expect(try await cloud.run(progress, on: machine, timeout: 60).stdout == "\(session) working\n")

        print("Lid opens")
        clock = Date()
        center.bringBack()
        await center.waitForIdle()
        print(String(format: "  total %.1fs", Date().timeIntervalSince(clock)))
        #expect(problems.isEmpty, "\(problems)")
        #expect(try String(contentsOf: repo.appendingPathComponent("app.txt"), encoding: .utf8) == "more work\nedited in the Vercel sandbox\n")
        #expect(try String(contentsOf: repo.appendingPathComponent("cloud.txt"), encoding: .utf8) == "new\n")
        #expect(try String(contentsOf: transcript, encoding: .utf8).split(separator: "\n").count == 2)
        let note = try #require(notes.first)
        #expect(note.kind == .returned && note.message == "Added cloud.txt.")
        #expect(note.prompt.contains("Carry on"), "It was still working, so it's told to carry on")

        // Lid closed again later: a command wakes it with its files. Claude was
        // stopped by Ctrl-C, which it handles by closing its turn, and the token
        // and the cloud's copy of the conversation are gone.
        print("Afterwards")
        _ = try await cloud.wake(existing: machine, name: "", allowCreate: false)
        let left = try await cloud.run("cat $HOME/signal; ls $HOME/.whattheport | grep token; find $HOME/.claude/projects -name '\(session).jsonl'", on: machine, timeout: 60)
        #expect(left.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "interrupted")
        #expect(try await cloud.run(progress, on: machine, timeout: 60).stdout == "\(session) stopped\n")
        // The machine shut down under Claude: its process id is all that's left.
        _ = try await cloud.run("echo 1 > $HOME/.whattheport/\(session).pid; rm -f $HOME/.whattheport/\(session).exit", on: machine, timeout: 60)
        #expect(try await cloud.run(progress, on: machine, timeout: 60).stdout == "\(session) stopped\n")
        try await cloud.stop(machine)
        // Stopping may be retried, so a stopped machine has to take it.
        try await cloud.stop(machine)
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
