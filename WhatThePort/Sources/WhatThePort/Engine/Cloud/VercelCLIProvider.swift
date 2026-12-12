import Darwin
import Foundation

/// Vercel Sandbox through the `vercel` command the person is already signed
/// in to, so there's no token or project to paste. The CLI refreshes its own
/// short-lived token, uses the current team and, when no project is linked,
/// its own `vercel-sandbox-default-project`.
struct VercelCLIProvider: CloudProvider {
    let kind = CloudProviderKind.vercel
    let cli: VercelCLI

    func verify() async throws {
        guard try await cli.signedInUser() != nil else { throw CloudError.unexpectedResponse(L10n.text("Run vercel login in a terminal.")) }
    }

    func wake(existing: CloudMachine?, name: String, allowCreate: Bool) async throws -> CloudMachine {
        let machine = CloudMachine(provider: .vercel, id: existing?.provider == .vercel ? existing!.id : name)
        // A stopped sandbox starts again when a command runs in it.
        let probe = try await cli.run(["sandbox", "exec", machine.id, "--", "true"], timeout: 180)
        if probe.status == 0 { return machine }
        let probeError = VercelCLI.withoutChatter(probe.stderr)
        guard allowCreate else {
            throw CloudError.transient(probeError.isEmpty ? "Vercel sandbox isn't reachable yet" : probeError)
        }
        // Keep session timeout bounded (2h Pro, 45m Hobby) so forgotten sandboxes stop billing promptly.
        var lastError = probeError
        for timeout in ["2h", "45m"] {
            let created = try await cli.run(["sandbox", "create", "--name", machine.id, "--timeout", timeout, "--tag", "app=whattheport"], timeout: 180)
            if created.status == 0 { return machine }
            let err = VercelCLI.withoutChatter(created.stderr)
            if !err.isEmpty { lastError = err }
        }
        throw CloudError.unexpectedResponse(lastError.isEmpty ? L10n.text("Vercel didn't create the sandbox") : lastError)
    }

    func run(_ script: String, on machine: CloudMachine, timeout: Int) async throws -> CloudCommandResult {
        let result = try await cli.run(["sandbox", "exec", machine.id, "--timeout", "\(timeout)s", "--", "bash", "-c", script],
                                       timeout: TimeInterval(timeout + 60))
        return CloudCommandResult(exitCode: Int(result.status), stdout: result.stdout, output: result.stdout + VercelCLI.withoutChatter(result.stderr))
    }

    func start(_ script: String, on machine: CloudMachine) async throws -> String {
        let launcher = "setsid nohup bash -c \(Shell.quote(script)) >/dev/null 2>&1 < /dev/null & echo $!"
        let result = try await run(launcher, on: machine, timeout: 60)
        guard result.succeeded, let pid = result.stdout.split(separator: "\n").last.map(String.init), Int(pid) != nil else {
            throw CloudError.commandFailed(result.output)
        }
        return pid
    }

    func isRunning(_ handle: String, on machine: CloudMachine) async throws -> Bool {
        guard let pid = Int(handle), pid > 0 else { return false }
        return try await run("kill -0 \(pid) 2>/dev/null", on: machine, timeout: 30).succeeded
    }

    func upload(archive: Data, into directory: String, on machine: CloudMachine) async throws {
        let unpack = try await upload(archive: archive, into: directory, then: "true", on: machine, timeout: 300)
        guard unpack.succeeded else { throw CloudError.commandFailed(unpack.output) }
    }

    func upload(archive: Data, into directory: String, then script: String, on machine: CloudMachine, timeout: Int) async throws -> CloudCommandResult {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("whattheport-upload-\(UUID().uuidString).tgz")
        try archive.write(to: local)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: local.path)
        defer { try? FileManager.default.removeItem(at: local) }
        let staging = "/tmp/whattheport-\(UUID().uuidString.prefix(8)).tgz"
        let copied = try await cli.run(["sandbox", "copy", local.path, "\(machine.id):\(staging)"], timeout: 600)
        guard copied.status == 0 else { throw CloudError.commandFailed(VercelCLI.withoutChatter(copied.stderr)) }
        // Deleted before `script` runs, whether or not it unpacked.
        return try await run("""
        mkdir -p \(Shell.quote(directory)) && tar -xzf \(Shell.quote(staging)) -C \(Shell.quote(directory)); UNPACKED=$?
        rm -f \(Shell.quote(staging))
        [ $UNPACKED = 0 ] || exit $UNPACKED
        \(script)
        """, on: machine, timeout: timeout)
    }

    func download(_ path: String, from machine: CloudMachine) async throws -> Data {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("whattheport-download-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: local) }
        let copied = try await cli.run(["sandbox", "copy", "\(machine.id):\(path)", local.path], timeout: 600)
        guard copied.status == 0 else { throw CloudError.commandFailed(VercelCLI.withoutChatter(copied.stderr)) }
        let size = (try? FileManager.default.attributesOfItem(atPath: local.path)[.size] as? Int) ?? 0
        guard size <= CloudHTTP.maxDownloadBytes else { throw CloudError.tooLarge(size / 1_048_576) }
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
struct VercelCLI: Sendable {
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
        if !fresh {
            let hit: (found: Bool, cli: VercelCLI?) = lock.withLock {
                if let cached, Date().timeIntervalSince(cached.checkedAt) < 60 { return (true, cached.cli) }
                return (false, nil)
            }
            if hit.found { return hit.cli }
        }
        // Perform shell lookup OUTSIDE the lock so a slow shell never deadlocks other callers.
        let cli = lookUp()
        lock.withLock { cached = (cli, Date()) }
        return cli
    }

    private static func lookUp() -> VercelCLI? {
        let envShell = ProcessInfo.processInfo.environment["SHELL"]
        let posixShells: Set<String> = ["zsh", "bash", "sh", "dash"]
        let shell = envShell.flatMap { !$0.isEmpty && posixShells.contains(($0 as NSString).lastPathComponent) ? $0 : nil } ?? "/bin/zsh"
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
        let real = (try? FileManager.default.destinationOfSymbolicLink(atPath: executable))
            .map { URL(fileURLWithPath: $0, relativeTo: URL(fileURLWithPath: executable).deletingLastPathComponent()).standardizedFileURL.path }
        let path = ([real.map { ($0 as NSString).deletingLastPathComponent }].compactMap { $0 } + folders + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"])
            .joined(separator: ":")
        return cli(executable, path: path)
    }

    private static func cli(_ executable: String, path: String) -> VercelCLI {
        var env: [String: String] = ["PATH": path, "HOME": NSHomeDirectory(), "USER": NSUserName(), "LANG": "en_US.UTF-8"]
        let preserved = ["HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "no_proxy",
                         "NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE", "XDG_CONFIG_HOME", "XDG_DATA_HOME"]
        let current = ProcessInfo.processInfo.environment
        for key in preserved {
            if let value = current[key], !value.isEmpty { env[key] = value }
        }
        return VercelCLI(executable: executable, environment: env)
    }

    /// The shell's answer for `command -v vercel` and its PATH.
    private static func askShell(_ shell: String, flags: String) -> (String, String)? {
        guard let res = Shell.run(
            shell,
            arguments: [flags, "printf '\\n@wtp-cli=%s\\n@wtp-path=%s\\n' \"$(command -v vercel)\" \"$PATH\""],
            timeout: 8
        ) else { return nil }
        let lines = String(decoding: res.output, as: UTF8.self).split(separator: "\n").map(String.init)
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

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        try? output.fileHandleForWriting.close()
        try? error.fileHandleForWriting.close()

        let box = PipeBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = (try? output.fileHandleForReading.readToEnd()) ?? Data()
            try? output.fileHandleForReading.close()
            box.setOut(data)
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = (try? error.fileHandleForReading.readToEnd()) ?? Data()
            try? error.fileHandleForReading.close()
            box.setErr(data)
            group.leave()
        }

        if done.wait(timeout: .now() + timeout) == .timedOut {
            let pid = process.processIdentifier
            if pid > 0 { kill(pid, SIGTERM) }
            if done.wait(timeout: .now() + 1) == .timedOut, pid > 0 {
                kill(pid, SIGKILL)
                _ = done.wait(timeout: .now() + 1)
            }
            _ = group.wait(timeout: .now() + 2)
            throw CloudError.timedOut("vercel " + arguments.prefix(2).joined(separator: " "))
        }
        _ = group.wait(timeout: .now() + 2)
        let (outData, errData) = box.snapshot()
        return Result(status: process.terminationStatus, stdout: String(decoding: outData, as: UTF8.self),
                      stderr: String(decoding: errData, as: UTF8.self))
    }

    private final class PipeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data()
        private var err = Data()
        func setOut(_ data: Data) { lock.withLock { out = data } }
        func setErr(_ data: Data) { lock.withLock { err = data } }
        func snapshot() -> (Data, Data) { lock.withLock { (out, err) } }
    }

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
