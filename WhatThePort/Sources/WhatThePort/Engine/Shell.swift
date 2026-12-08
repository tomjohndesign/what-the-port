import Darwin
import Foundation

/// Shared shell-quoting, identifier validation, terminal sanitization, and
/// bounded subprocess helpers used across Engine, Cloud, and Terminal.
enum Shell {
    /// Quotes a single shell word for POSIX `/bin/sh` / `/bin/zsh` / `/bin/bash`.
    /// Empty strings are always quoted as `''`.
    static func quote(_ value: String) -> String {
        guard !value.isEmpty else { return "''" }
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./:=@%+,"))
        if value.unicodeScalars.allSatisfy(safe.contains) { return value }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Strict allowlist for agent session IDs (UUIDs and safe slug IDs).
    /// Rejects leading `-` (CLI flag injection), path separators, `..`,
    /// whitespace, and shell metacharacters.
    static func isSafeSessionID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 128, !id.contains("..") else { return false }
        guard let first = id.unicodeScalars.first, CharacterSet.alphanumerics.contains(first) else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        return id.unicodeScalars.allSatisfy(allowed.contains)
    }

    /// Strict allowlist for Docker/container IDs interpolated into Unix-socket HTTP paths.
    static func isSafeContainerID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 128, !id.contains("..") else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        return id.unicodeScalars.allSatisfy(allowed.contains)
    }

    /// Strict allowlist for Colima profile names interpolated into `~/.colima/<profile>/docker.sock`.
    static func isSafeProfileName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 64, name != ".", name != "..", !name.contains("..") else { return false }
        guard let first = name.unicodeScalars.first, CharacterSet.alphanumerics.contains(first) else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        return name.unicodeScalars.allSatisfy(allowed.contains)
    }

    /// Strips ANSI CSI/OSC escape sequences and C0/C1 control characters from
    /// untrusted text (repo names, branches, PR titles, commands) before writing
    /// to a terminal.
    static func sanitizeTerminalText(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        let scalars = Array(text.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let s = scalars[i]
            if s.value == 0x1B {
                i += 1
                guard i < scalars.count else { break }
                let next = scalars[i].value
                if next == 0x5B { // CSI: ESC [ ... final byte 0x40..0x7E
                    i += 1
                    while i < scalars.count, !(0x40...0x7E).contains(scalars[i].value) { i += 1 }
                    if i < scalars.count { i += 1 }
                } else if next == 0x5D { // OSC: ESC ] ... BEL or ST (ESC \)
                    i += 1
                    while i < scalars.count {
                        if scalars[i].value == 0x07 { i += 1; break }
                        if scalars[i].value == 0x1B, i + 1 < scalars.count, scalars[i + 1].value == 0x5C { i += 2; break }
                        i += 1
                    }
                } else {
                    i += 1
                }
                continue
            }
            if s.value == 0x09 { // Tab -> single space
                result.append(" ")
            } else if s.value >= 0x20, s.value != 0x7F, !(0x80...0x9F).contains(s.value) {
                result.unicodeScalars.append(s)
            }
            i += 1
        }
        return result
    }

    /// Marks a file descriptor close-on-exec so spawned children never inherit it.
    static func setCloseOnExec(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFD)
        if flags >= 0 { _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC) }
    }

    /// Runs a subprocess with a wall-clock timeout and `stdin = /dev/null`,
    /// draining stdout concurrently so pipe buffers never deadlock.
    static func run(_ executable: String, arguments: [String], directory: String? = nil,
                    timeout: TimeInterval = 10) -> (status: Int32, output: Data)? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var data = Data()
            var timedOut = false
        }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }

        do {
            try process.run()
        } catch {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            return nil
        }
        try? pipe.fileHandleForWriting.close()

        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            try? pipe.fileHandleForReading.close()
            box.lock.withLock { box.data = data }
            readGroup.leave()
        }

        if done.wait(timeout: .now() + timeout) == .timedOut {
            box.lock.withLock { box.timedOut = true }
            let pid = process.processIdentifier
            if pid > 0 { kill(pid, SIGTERM) }
            if done.wait(timeout: .now() + 1) == .timedOut, pid > 0 {
                kill(pid, SIGKILL)
                _ = done.wait(timeout: .now() + 1)
            }
            _ = readGroup.wait(timeout: .now() + 1)
            return nil
        }
        _ = readGroup.wait(timeout: .now() + 2)
        let timedOut = box.lock.withLock { box.timedOut }
        guard !timedOut else { return nil }
        return (process.terminationStatus, box.lock.withLock { box.data })
    }
}
