import Darwin
import Foundation

/// The app that runs a Claude Code session, which decides how it comes back.
enum AgentHarness: String, Codable {
    /// A terminal window. It's reopened with `claude --resume`.
    case terminal
    /// Conductor runs `claude --resume=<id>` again when you next send a
    /// message, and reads the conversation file then, cloud turns included.
    case conductor
    /// Another app driving Claude Code through its SDK. Left alone, since
    /// it may restart the process or keep its own copy of the conversation.
    case other

    var canMove: Bool { self != .other }

    /// From Claude Code's `entrypoint` and the paths of its executable and parent.
    static func classify(entrypoint: String, executable: String, parent: String) -> AgentHarness {
        if executable.contains("/com.conductor.app/") || parent.contains("/com.conductor.app/") { return .conductor }
        return entrypoint == "cli" ? .terminal : .other
    }
}

/// A chat in Conductor, which opens it from a link.
struct ConductorChat: Codable, Equatable {
    let workspace: String
    let session: String?

    var url: URL? {
        var link = URLComponents(string: "conductor://workspace")
        link?.queryItems = [URLQueryItem(name: "id", value: workspace)] + (session.map { [URLQueryItem(name: "session", value: $0)] } ?? [])
        return link?.url
    }
}

/// A Claude Code process running on this Mac right now.
struct LiveClaudeSession: Equatable {
    let pid: pid_t
    let sessionID: String
    let directory: String
    let busy: Bool
    let harness: AgentHarness
    let name: String?
    /// When `busy` last changed, if Claude Code said.
    var statusSince: Date? = nil

    /// The Conductor chat running the session, from its environment.
    var conductorChat: ConductorChat? {
        guard harness == .conductor, let environment = ProcessInspector.arguments(pid)?.environment,
              let workspace = environment["CONDUCTOR_WORKSPACE_ID"], Shell.isSafeSessionID(workspace) else { return nil }
        return ConductorChat(workspace: workspace, session: environment["CONDUCTOR_SESSION_ID"].flatMap { Shell.isSafeSessionID($0) ? $0 : nil })
    }
}

/// Reads `~/.claude/sessions/<pid>.json`, which each running Claude Code
/// writes with its session id, folder and whether it's working (`busy`) or
/// waiting for you (`idle`). The format isn't documented, so anything
/// unexpected is skipped rather than guessed at.
///
/// `busy` only covers the model writing: while a command it started runs (a
/// build, the tests) the file says `idle`. So an idle session also counts as
/// working while a command it started as it went idle is still running. The
/// shell for that command starts a moment before the switch to `idle`; a dev
/// server left running from an earlier step started long before it, and a
/// command waiting for approval hasn't started at all.
enum LiveAgentSessions {
    static func claude(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [LiveClaudeSession] {
        let folder = home.appendingPathComponent(".claude/sessions")
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return [] }
        let parsed: [LiveClaudeSession] = files.filter { $0.pathExtension == "json" }.compactMap { url in
            guard let data = try? Data(contentsOf: url),
                  let session = parse(data, isAlive: isAlive, harness: { harness(of: $0, entrypoint: $1) }) else { return nil }
            guard !session.busy, let since = session.statusSince,
                  isRunningCommand(session.pid, startedAfter: since.addingTimeInterval(-3)) else { return session }
            return LiveClaudeSession(pid: session.pid, sessionID: session.sessionID, directory: session.directory,
                                     busy: true, harness: session.harness, name: session.name, statusSince: since)
        }
        .sorted { $0.pid < $1.pid }
        // Deduplicate by sessionID so two PIDs referencing one transcript never launch
        // competing cloud `claude --resume` instances on the same JSONL file.
        var seen = Set<String>()
        return parsed.filter { seen.insert($0.sessionID).inserted }
    }

    /// Claude Code runs each command in a shell of its own, so a shell among
    /// its children that started after `date` is a command it ran then. (Its
    /// MCP servers are children too, but they're programs such as `node`.)
    static func isRunningCommand(_ pid: pid_t, startedAfter date: Date) -> Bool {
        var children = [pid_t](repeating: 0, count: 256)
        // `proc_listchildpids` returns the number of pids written (unlike `proc_listpids`, which returns bytes).
        let count = proc_listchildpids(pid, &children, Int32(children.count * MemoryLayout<pid_t>.size))
        guard count > 0 else { return false }
        return children.prefix(min(Int(count), children.count)).contains { child in
            guard child > 0, isShell(path(of: child)) else { return false }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(child, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
            let started = Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000)
            return started >= date
        }
    }

    static func isShell(_ path: String) -> Bool {
        ["zsh", "bash", "sh", "fish", "dash", "ksh", "tcsh", "nu"].contains((path as NSString).lastPathComponent)
    }

    static func parse(_ data: Data, isAlive: (pid_t) -> Bool,
                      harness: (pid_t, String) -> AgentHarness) -> LiveClaudeSession? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pid = (object["pid"] as? NSNumber)?.int32Value, pid > 0,
              let session = object["sessionId"] as? String, Shell.isSafeSessionID(session),
              let cwd = object["cwd"] as? String, !cwd.isEmpty,
              isAlive(pid) else { return nil }
        return LiveClaudeSession(pid: pid, sessionID: session, directory: cwd,
                                 busy: (object["status"] as? String) == "busy",
                                 harness: harness(pid, object["entrypoint"] as? String ?? ""),
                                 name: object["name"] as? String,
                                 statusSince: (object["statusUpdatedAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) })
    }

    static func harness(of pid: pid_t, entrypoint: String) -> AgentHarness {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let parent = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? pid_t(info.pbi_ppid) : 0
        return AgentHarness.classify(entrypoint: entrypoint, executable: path(of: pid), parent: parent > 1 ? path(of: parent) : "")
    }

    private static func path(of pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return "" }
        return String(cString: buffer)
    }

    /// The process exists, belongs to the current user, and is Claude Code, not
    /// a reused pid. For generic `node`/`bun` runtimes, also verifies its argv
    /// references Claude Code so a reused dev-server PID is never signalled.
    static func isAlive(_ pid: pid_t) -> Bool {
        guard pid > 0, kill(pid, 0) == 0 else { return false }
        let executable = path(of: pid)
        guard isClaudeExecutable(executable) else { return false }
        let lowered = executable.lowercased()
        if lowered.contains("claude") { return true }
        guard let args = ProcessInspector.arguments(pid) else { return false }
        return args.arguments.prefix(4).contains { $0.lowercased().contains("claude") }
    }

    static func isClaudeExecutable(_ path: String) -> Bool {
        let lowered = path.lowercased()
        let name = (lowered as NSString).lastPathComponent
        return lowered.contains("claude") || name == "node" || name == "bun"
    }
}

/// Where Claude Code keeps a conversation on disk.
enum ClaudeTranscripts {
    /// The project folder name: the working directory with every character
    /// that isn't a letter or digit replaced by `-`.
    static func folderName(for directory: String) -> String {
        String(directory.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
    }

    /// The transcript, found by id across every project folder, since long
    /// paths are shortened with a hash we can't recompute.
    static func transcript(for session: String, directory: String,
                           home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        let projects = home.appendingPathComponent(".claude/projects")
        let direct = projects.appendingPathComponent(folderName(for: directory)).appendingPathComponent("\(session).jsonl")
        if FileManager.default.fileExists(atPath: direct.path) { return direct }
        guard let folders = try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil) else { return nil }
        return folders.map { $0.appendingPathComponent("\(session).jsonl") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }
}
