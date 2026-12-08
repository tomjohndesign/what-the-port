import Darwin
import Foundation

enum ProcessControl {
    static var forceQuitDelay: TimeInterval {
        let seconds = UserDefaults.standard.double(forKey: Preferences.forceQuitSeconds)
        return seconds > 0 ? seconds : 3
    }

    /// Sends SIGTERM to every process in the server's tree, then SIGKILL to
    /// anything still running after a grace period. A paused process only sees
    /// SIGTERM once it's continued, so SIGCONT follows it. Polls for exit so
    /// graceful servers complete immediately instead of stalling the full delay.
    static func stop(_ server: Server, completion: (() -> Void)? = nil) {
        let targets = server.processStarts
        send(SIGTERM, to: targets)
        send(SIGCONT, to: targets)
        let deadline = Date().addingTimeInterval(forceQuitDelay)
        DispatchQueue.global(qos: .utility).async {
            while Date() < deadline {
                if !anyAlive(targets) {
                    if let completion { DispatchQueue.main.async(execute: completion) }
                    return
                }
                usleep(50_000)
            }
            send(SIGKILL, to: targets)
            if let completion { DispatchQueue.main.async(execute: completion) }
        }
    }

    /// Freezes every process in the server's tree. It keeps its port and memory
    /// but uses no CPU, and requests wait until it's resumed.
    static func pause(_ server: Server) {
        send(SIGSTOP, to: server.pauseTargets)
    }

    static func resume(_ server: Server) {
        send(SIGCONT, to: server.processStarts)
    }

    /// Each pid is re-checked against its start time first so a reused pid is
    /// never signalled.
    private static func send(_ signal: Int32, to targets: [pid_t: Date]) {
        for (pid, startedAt) in targets where isSameProcess(pid, startedAt: startedAt) {
            kill(pid, signal)
        }
    }

    private static func anyAlive(_ targets: [pid_t: Date]) -> Bool {
        targets.contains { pid, startedAt in isSameProcess(pid, startedAt: startedAt) }
    }

    /// Stops the server and relaunches the same command, in the same directory,
    /// with the same environment. Output goes to ~/Library/Logs/WhatThePort.
    static func restart(_ server: Server, completion: ((Bool) -> Void)? = nil) {
        guard let launch = server.launch, let cwd = server.launchDirectory ?? server.cwd,
              FileManager.default.fileExists(atPath: cwd),
              let spec = launchSpec(for: launch) else {
            completion?(false)
            return
        }
        stop(server) {
            DispatchQueue.global(qos: .utility).async {
                // Give the kernel a moment to release the port, then attempt relaunch
                // so a slow socket teardown doesn't silently leave the server dead.
                var freed = isPortFree(server.port)
                for _ in 0..<20 where !freed {
                    usleep(250_000)
                    freed = isPortFree(server.port)
                }
                let launched = spawn(spec, environment: launch.environment, cwd: cwd, port: server.port) != nil
                DispatchQueue.main.async { completion?(launched) }
            }
        }
    }

    struct LaunchSpec: Equatable {
        let executable: String
        let arguments: [String]
    }

    private static let shells: [String: String] = [
        "sh": "/bin/sh",
        "bash": "/bin/bash",
        "zsh": "/bin/zsh",
        "dash": "/bin/dash",
    ]

    /// Shell metacharacters that must never appear in a rewritten single-string
    /// process title (such as `npm run dev` or `next-server (v16.0.0)`).
    private static let titleMetacharacters = CharacterSet(charactersIn: ";|&$`()<>\n\r\\'\"{}*?[]~#")

    /// Builds a direct exec specification when intact argv is available, or a
    /// safely-validated invocation for `sh -c` wrappers and simple rewritten
    /// process titles (`npm run dev`). Returns nil if a rewritten process title
    /// contains shell metacharacters.
    static func launchSpec(for launch: ProcArgs) -> LaunchSpec? {
        guard let rawFirst = launch.arguments.first else { return nil }
        let first = rawFirst.trimmingCharacters(in: .whitespaces)
        guard !first.isEmpty else { return nil }

        let base = (first as NSString).lastPathComponent
        if let shellPath = shells[base], launch.arguments.count >= 3, launch.arguments[1] == "-c" {
            let script = launch.arguments[2]
            guard !script.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            let executable = first.hasPrefix("/") ? first : shellPath
            return LaunchSpec(executable: executable, arguments: ["-c", script])
        }

        // Single-element rewritten process titles (e.g. `npm run dev -p 3000` or
        // `next-server (v16.0.0)`). Reject any shell metacharacters and quote
        // every token so untrusted process titles can never inject shell commands.
        if launch.arguments.count == 1, first.contains(where: \.isWhitespace) {
            let cleaned: String
            if let paren = first.range(of: " (") {
                cleaned = String(first[..<paren.lowerBound])
            } else {
                cleaned = first
            }
            guard cleaned.unicodeScalars.allSatisfy({ !titleMetacharacters.contains($0) }) else { return nil }
            let tokens = cleaned.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !tokens.isEmpty else { return nil }
            let command = tokens.map(Shell.quote).joined(separator: " ")
            return LaunchSpec(executable: "/bin/zsh", arguments: ["-c", command])
        }

        let executable = first.hasPrefix("/") ? first : launch.executablePath
        guard !executable.isEmpty else { return nil }
        return LaunchSpec(executable: executable, arguments: Array(launch.arguments.dropFirst()))
    }

    /// Human-readable / shell-safe command string for a launch, or nil if unsafe.
    static func shellCommand(for launch: ProcArgs) -> String? {
        guard let spec = launchSpec(for: launch) else { return nil }
        if shells.values.contains(spec.executable), spec.arguments.count == 2, spec.arguments[0] == "-c" {
            return spec.arguments[1]
        }
        return ([spec.executable] + spec.arguments).map(Shell.quote).joined(separator: " ")
    }

    private static let reaperLock = NSLock()
    nonisolated(unsafe) private static var reapers: [pid_t: DispatchSourceProcess] = [:]

    /// Spawns using `posix_spawn` with `POSIX_SPAWN_SETSIGDEF`,
    /// `POSIX_SPAWN_SETSIGMASK`, `POSIX_SPAWN_SETSID`, and
    /// `POSIX_SPAWN_CLOEXEC_DEFAULT` so restarted servers start with an empty
    /// signal mask, default signal dispositions, their own session/process group,
    /// and no inherited file descriptors, and reaps them when they exit.
    @discardableResult
    static func spawn(_ spec: LaunchSpec, environment: [String: String], cwd: String, port: Int) -> pid_t? {
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/WhatThePort")
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let logPath = logs.appendingPathComponent("port-\(port).log").path

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        posix_spawn_file_actions_addchdir_np(&fileActions, cwd)
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, logPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        posix_spawn_file_actions_adddup2(&fileActions, STDOUT_FILENO, STDERR_FILENO)

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attr) }

        var defaultSignals = sigset_t()
        sigfillset(&defaultSignals)
        posix_spawnattr_setsigdefault(&attr, &defaultSignals)

        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attr, &emptyMask)

        let flags = Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)
        posix_spawnattr_setflags(&attr, flags)

        let env = environment.isEmpty ? ProcessInfo.processInfo.environment : environment
        let argvStrings = [spec.executable] + spec.arguments
        let envStrings = env.map { "\($0.key)=\($0.value)" }

        let argvPointers = argvStrings.map { strdup($0) } + [nil]
        let envPointers = envStrings.map { strdup($0) } + [nil]
        defer {
            argvPointers.forEach { if let p = $0 { free(p) } }
            envPointers.forEach { if let p = $0 { free(p) } }
        }

        var child: pid_t = 0
        let status = posix_spawn(&child, spec.executable, &fileActions, &attr, argvPointers, envPointers)
        guard status == 0, child > 0 else { return nil }
        reapWhenExited(child)
        return child
    }

    private static func reapWhenExited(_ pid: pid_t) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
        let releaseSource = {
            let removed: DispatchSourceProcess? = reaperLock.withLock { reapers.removeValue(forKey: pid) }
            removed?.cancel()
        }
        source.setEventHandler {
            var exitStatus: Int32 = 0
            while true {
                let reaped = waitpid(pid, &exitStatus, 0)
                if reaped == pid || (reaped < 0 && errno != EINTR) { break }
            }
            releaseSource()
        }
        reaperLock.withLock { reapers[pid] = source }
        source.resume()

        // Close the race where the child exited before the dispatch source armed.
        var exitStatus: Int32 = 0
        let early = waitpid(pid, &exitStatus, WNOHANG)
        if early == pid || (early < 0 && errno == ECHILD) {
            releaseSource()
        }
    }

    static func isSameProcess(_ pid: pid_t, startedAt: Date?) -> Bool {
        guard pid > 1, pid != getpid(), let startedAt,
              let snapshot = ProcessInspector.snapshot(pid) else { return false }
        return abs(snapshot.startTime.timeIntervalSince(startedAt)) < 0.05
    }

    /// A port is free only when nothing accepts on either loopback address.
    /// Vite and other Node servers bound to "localhost" often listen on ::1
    /// alone, so checking 127.0.0.1 by itself reports them as gone too early.
    static func isPortFree(_ port: Int) -> Bool {
        guard let portNumber = UInt16(exactly: port), portNumber > 0 else { return true }
        return !acceptsIPv4(portNumber) && !acceptsIPv6(portNumber)
    }

    private static func acceptsIPv4(_ port: UInt16) -> Bool {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port.bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return connects(AF_INET, to: &address)
    }

    private static func acceptsIPv6(_ port: UInt16) -> Bool {
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = in_port_t(port.bigEndian)
        address.sin6_addr = in6addr_loopback
        return connects(AF_INET6, to: &address)
    }

    private static func connects<Address>(_ family: Int32, to address: inout Address) -> Bool {
        let fd = Darwin.socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        Shell.setCloseOnExec(fd)
        defer { close(fd) }

        // Non-blocking connect with short poll timeout so a paused server or
        // full listen backlog never blocks for macOS's 75-second SYN timeout.
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<Address>.size))
            }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&pfd, 1, 200)
        guard ready > 0 else { return false }
        var socketError: Int32 = 0
        var errorLen = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &errorLen) == 0 else { return false }
        return socketError == 0
    }
}
