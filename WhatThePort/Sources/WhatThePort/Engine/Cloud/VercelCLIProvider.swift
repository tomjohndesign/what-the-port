import Foundation

/// Vercel Sandbox through the `vercel` command the person is already signed
/// in to, so there's no token or project to paste. The CLI refreshes its own
/// short-lived token, uses the current team and, when no project is linked,
/// its own `vercel-sandbox-default-project`.
///
/// Checked against a real sandbox on 2026-12-01 (Vercel CLI 65.14.0):
/// - The machine is Ubuntu with passwordless `sudo` and Claude Code installed.
/// - Running a command on a stopped sandbox starts it again in about 2 s,
///   with its files, so waking is just running something.
/// - `exec` has no detach option, but a `setsid nohup … &` child keeps
///   running after the `exec` returns.
/// - The command's output is on stdout; the CLI's own messages are on stderr.
struct VercelCLIProvider: CloudProvider {
    let kind = CloudProviderKind.vercel
    let cli: VercelCLI

    func verify() async throws {
        guard try await cli.signedInUser() != nil else { throw CloudError.unexpectedResponse(L10n.text("Run vercel login in a terminal.")) }
    }

    func wake(existing: CloudMachine?, name: String) async throws -> CloudMachine {
        let machine = CloudMachine(provider: .vercel, id: existing?.provider == .vercel ? existing!.id : name)
        // A stopped sandbox starts again when a command runs in it.
        if try await cli.run(["sandbox", "exec", machine.id, "--", "true"], timeout: 180).status == 0 { return machine }
        // Pro and Enterprise allow 24-hour sessions, Hobby 45 minutes.
        for timeout in ["24h", "45m"] {
            let created = try await cli.run(["sandbox", "create", "--name", machine.id, "--timeout", timeout, "--tag", "app=whattheport"], timeout: 180)
            if created.status == 0 { return machine }
        }
        throw CloudError.unexpectedResponse(L10n.text("Vercel didn't create the sandbox"))
    }

    func run(_ script: String, on machine: CloudMachine, timeout: Int) async throws -> CloudCommandResult {
        let result = try await cli.run(["sandbox", "exec", machine.id, "--timeout", "\(timeout)s", "--", "bash", "-c", script],
                                       timeout: TimeInterval(timeout + 60))
        return CloudCommandResult(exitCode: Int(result.status), stdout: result.stdout, output: result.stdout + VercelCLI.withoutChatter(result.stderr))
    }

    func start(_ script: String, on machine: CloudMachine) async throws -> String {
        let launcher = "setsid nohup bash -c \(shellQuote(script)) >/dev/null 2>&1 < /dev/null & echo $!"
        let result = try await run(launcher, on: machine, timeout: 60)
        guard result.succeeded, let pid = result.stdout.split(separator: "\n").last.map(String.init), Int(pid) != nil else {
            throw CloudError.commandFailed(result.output)
        }
        return pid
    }

    func isRunning(_ handle: String, on machine: CloudMachine) async throws -> Bool {
        try await run("kill -0 \(Int(handle) ?? 0) 2>/dev/null", on: machine, timeout: 30).succeeded
    }

    func upload(archive: Data, into directory: String, on machine: CloudMachine) async throws {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("whattheport-upload-\(UUID().uuidString).tgz")
        try archive.write(to: local)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: local.path)
        defer { try? FileManager.default.removeItem(at: local) }
        let staging = "/tmp/whattheport-\(UUID().uuidString.prefix(8)).tgz"
        let copied = try await cli.run(["sandbox", "copy", local.path, "\(machine.id):\(staging)"], timeout: 600)
        guard copied.status == 0 else { throw CloudError.commandFailed(VercelCLI.withoutChatter(copied.stderr)) }
        let unpack = try await run("mkdir -p \(shellQuote(directory)) && tar -xzf \(staging) -C \(shellQuote(directory)) && rm -f \(staging)",
                                   on: machine, timeout: 300)
        guard unpack.succeeded else { throw CloudError.commandFailed(unpack.output) }
    }

    func download(_ path: String, from machine: CloudMachine) async throws -> Data {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("whattheport-download-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: local) }
        let copied = try await cli.run(["sandbox", "copy", "\(machine.id):\(path)", local.path], timeout: 600)
        guard copied.status == 0 else { throw CloudError.commandFailed(VercelCLI.withoutChatter(copied.stderr)) }
        return try Data(contentsOf: local)
    }

    func stop(_ machine: CloudMachine) async throws {
        let stopped = try await cli.run(["sandbox", "stop", machine.id], timeout: 120)
        guard stopped.status == 0 else { throw CloudError.commandFailed(VercelCLI.withoutChatter(stopped.stderr)) }
    }
}

/// Finds and runs the `vercel` command. Apps opened from the Dock don't get
/// the shell's PATH, and `vercel` is a Node script, so both the command and
/// the PATH come from the person's login shell.
struct VercelCLI {
    let executable: String
    let environment: [String: String]

    struct Result {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: (cli: VercelCLI?, checkedAt: Date)?

    /// The CLI if it's installed, looked up at most once a minute.
    static func find(fresh: Bool = false) -> VercelCLI? {
        lock.lock()
        defer { lock.unlock() }
        // `fresh` notices an install that just finished in the terminal.
        if !fresh, let cached, Date().timeIntervalSince(cached.checkedAt) < 60 { return cached.cli }
        let cli = lookUp()
        cached = (cli, Date())
        return cli
    }

    private static func lookUp() -> VercelCLI? {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        // Interactive first: many people add ~/.local/bin, npm's or pnpm's
        // folder to PATH in .zshrc, which a non-interactive login shell skips.
        for flags in ["-ilc", "-lc"] {
            if let (executable, path) = askShell(shell, flags: flags) { return cli(executable, path: path) }
        }
        // Where installers usually put it, for shells that can't be asked.
        let home = NSHomeDirectory()
        let folders = [home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", home + "/homebrew/bin",
                       home + "/.npm-global/bin", home + "/Library/pnpm", home + "/.bun/bin", home + "/.volta/bin", home + "/.yarn/bin"]
        guard let executable = folders.map({ $0 + "/vercel" }).first(where: FileManager.default.isExecutableFile(atPath:)) else { return nil }
        // `vercel` is a Node script, so Node has to be on its PATH too: it's
        // usually beside the script's real location or in one of these folders.
        let real = (try? FileManager.default.destinationOfSymbolicLink(atPath: executable))
            .map { URL(fileURLWithPath: $0, relativeTo: URL(fileURLWithPath: executable).deletingLastPathComponent()).standardizedFileURL.path }
        let path = ([real.map { ($0 as NSString).deletingLastPathComponent }].compactMap { $0 } + folders + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"])
            .joined(separator: ":")
        return cli(executable, path: path)
    }

    private static func cli(_ executable: String, path: String) -> VercelCLI {
        VercelCLI(executable: executable,
                  environment: ["PATH": path, "HOME": NSHomeDirectory(), "USER": NSUserName(), "LANG": "en_US.UTF-8"])
    }

    /// The shell's answer for `command -v vercel` and its PATH. An interactive
    /// shell can print a prompt or plugin output too, so the answers are
    /// marked, and a shell that takes more than 10 seconds is given up on.
    private static func askShell(_ shell: String, flags: String) -> (String, String)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = [flags, "printf '\\n@wtp-cli=%s\\n@wtp-path=%s\\n' \"$(command -v vercel)\" \"$PATH\""]
        process.environment = ProcessInfo.processInfo.environment.merging(["TERM": "dumb"]) { $1 }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: killer)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        killer.cancel()
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        func value(_ key: String) -> String? {
            lines.last { $0.hasPrefix(key) }.map { String($0.dropFirst(key.count)) }
        }
        guard let executable = value("@wtp-cli="), executable.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: executable),
              let path = value("@wtp-path="), !path.isEmpty else { return nil }
        return (executable, path)
    }

    /// The account the CLI is signed in to, or nil when signed out. Signed
    /// out, `vercel whoami` still exits 0 but prints nothing on stdout.
    func signedInUser() async throws -> String? {
        let result = try await run(["whoami"], timeout: 30)
        let user = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0, !user.isEmpty, !user.hasPrefix(">"), !user.contains(" ") else { return nil }
        return user
    }

    /// Runs `vercel --non-interactive <arguments>`, so it never waits for a
    /// sign-in or a prompt, and kills it after `timeout` seconds.
    func run(_ arguments: [String], timeout: TimeInterval) async throws -> Result {
        let cli = self
        return try await Task.detached { try cli.runBlocking(arguments, timeout: timeout) }.value
    }

    private func runBlocking(_ arguments: [String], timeout: TimeInterval) throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["--non-interactive"] + arguments
        process.environment = environment
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        let output = Pipe(), error = Pipe()
        process.standardOutput = output
        process.standardError = error
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let expired = TimeoutFlag()
        let killer = DispatchWorkItem {
            guard process.isRunning else { return }
            expired.value = true
            process.terminate()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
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
        killer.cancel()
        if expired.value { throw CloudError.timedOut("vercel " + arguments.prefix(2).joined(separator: " ")) }
        return Result(status: process.terminationStatus, stdout: String(decoding: data, as: UTF8.self),
                      stderr: String(decoding: errorData, as: UTF8.self))
    }

    private final class TimeoutFlag: @unchecked Sendable { var value = false }

    /// stderr without the CLI's banner, update notices and the echo of the
    /// command it ran, leaving the command's own errors.
    static func withoutChatter(_ stderr: String) -> String {
        stderr.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return !(trimmed.hasPrefix("Vercel CLI ") || trimmed.hasPrefix("$ ") || trimmed.hasPrefix("⚠") || trimmed.hasPrefix("╰")
                     || trimmed.hasPrefix("<claude-code-hint") || trimmed.hasPrefix("> [debug]"))
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
