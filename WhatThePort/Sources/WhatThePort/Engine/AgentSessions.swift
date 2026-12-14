import Foundation

enum AgentKind: String {
    case claudeCode = "Claude Code"
    case codex = "Codex"

    var resumeCommand: String {
        switch self {
        case .claudeCode: return "claude --resume"
        case .codex: return "codex resume"
        }
    }
}

struct AgentSession: Equatable {
    let kind: AgentKind
    let id: String
    let title: String?
    let transcript: URL?
    let startedAt: Date?
    /// The directory the agent was started in, used to resume it.
    let directory: String?
    /// True while the agent is in the middle of a turn.
    var isWorking = false

    var shortID: String { String(id.prefix(8)) }
    var workingText: String { L10n.format("%@ is working", kind.rawValue) }
}

/// Links a server to the coding-agent session that started it.
///
/// Claude Code exports `CLAUDE_CODE_SESSION_ID` to every command it runs, so a
/// server's environment identifies its session exactly. Codex sessions are
/// matched by working directory against `~/.codex/sessions`.
///
/// Whether the agent is working comes from Claude Code's live status files in
/// `~/.claude/sessions`, and from the open task in a Codex session's log.
final class AgentSessionResolver {
    private let home: URL
    private var claudeCache: [String: (session: AgentSession, checkedAt: Date)] = [:]
    private var codexIndex: [String: AgentSession] = [:]
    private var codexIndexedAt: Date = .distantPast
    private var busyClaudeSessions: Set<String> = []
    private var claudeStatusReadAt: Date = .distantPast
    private var codexWorking: [URL: (modified: Date, working: Bool)] = [:]

    /// A Codex log untouched for this long is a crashed or abandoned turn, not a working one.
    static let codexStaleAfter: TimeInterval = 10 * 60

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
    }

    func resolve(environment: [String: String], cwd: String?, claude: Bool = true, codex: Bool = true) -> AgentSession? {
        guard var session = match(environment: environment, cwd: cwd, claude: claude, codex: codex) else { return nil }
        switch session.kind {
        case .claudeCode: session.isWorking = claudeIsBusy(id: session.id)
        case .codex: session.isWorking = session.transcript.map(codexIsWorking) ?? false
        }
        return session
    }

    private func match(environment: [String: String], cwd: String?, claude: Bool, codex: Bool) -> AgentSession? {
        if claude, let id = environment["CLAUDE_CODE_SESSION_ID"], Shell.isSafeSessionID(id) {
            return claudeSession(id: id)
        }
        // A server started by Claude Code shouldn't be claimed by a Codex session in the same folder.
        guard codex, environment["CLAUDE_CODE_SESSION_ID"] == nil, let cwd else { return nil }
        refreshCodexIndexIfNeeded()
        // Walk up from the server's directory, but never match a session that was
        // started in the home folder or above; that would claim every server.
        let homePath = (home.path as NSString).standardizingPath
        var directory = (cwd as NSString).standardizingPath
        while directory != homePath, directory != "/", !directory.isEmpty {
            if let session = codexIndex[directory] { return session }
            let parent = (directory as NSString).deletingLastPathComponent
            if parent == directory { break }
            directory = parent
        }
        return nil
    }

    // MARK: - Claude Code

    private func claudeSession(id: String) -> AgentSession {
        if let cached = claudeCache[id], Date().timeIntervalSince(cached.checkedAt) < 30 {
            return cached.session
        }
        let transcript = findClaudeTranscript(id: id)
        var title: String?
        var directory: String?
        if let transcript {
            // Titles are appended as the session goes, so the newest is near the end.
            let head = Self.readHead(of: transcript, bytes: 256 * 1024)
            title = Self.title(of: transcript, head: head)
            directory = Self.firstValue(of: "cwd", in: head)
        }
        let created = transcript.flatMap { try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate }
        let session = AgentSession(kind: .claudeCode, id: id, title: title, transcript: transcript, startedAt: created, directory: directory)
        claudeCache[id] = (session, Date())
        return session
    }

    /// Claude Code keeps `~/.claude/sessions/<pid>.json` up to date with each
    /// running session's status. Keyed by session ID rather than pid, so a
    /// resumed session still counts. Read at most once a second for all servers.
    private func claudeIsBusy(id: String) -> Bool {
        if Date().timeIntervalSince(claudeStatusReadAt) >= 1 {
            claudeStatusReadAt = Date()
            busyClaudeSessions = Self.busyClaudeSessions(in: home.appendingPathComponent(".claude/sessions"))
        }
        return busyClaudeSessions.contains(id)
    }

    static func busyClaudeSessions(in folder: URL, isAlive: (pid_t) -> Bool = { $0 > 0 && kill($0, 0) == 0 }) -> Set<String> {
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return [] }
        var busy: Set<String> = []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["status"] as? String == "busy",
                  let id = object["sessionId"] as? String, Shell.isSafeSessionID(id),
                  // A session that crashed mid-turn leaves its file behind.
                  let pid = (object["pid"] as? NSNumber)?.int32Value, pid > 0, isAlive(pid) else { continue }
            busy.insert(id)
        }
        return busy
    }

    private func findClaudeTranscript(id: String) -> URL? {
        guard Shell.isSafeSessionID(id) else { return nil }
        let projects = home.appendingPathComponent(".claude/projects")
        guard let folders = try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil) else { return nil }
        for folder in folders {
            let candidate = folder.appendingPathComponent("\(id).jsonl")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    /// The conversation's title, as Claude Code last wrote it, or its first prompt.
    static func title(of transcript: URL, head: String? = nil) -> String? {
        // Titles are appended as the session goes, so the newest is near the end.
        let head = head ?? readHead(of: transcript, bytes: 256 * 1024)
        return lastTitle(in: readTail(of: transcript, bytes: 512 * 1024)) ?? lastTitle(in: head) ?? firstPrompt(in: head)
    }

    private static func lastTitle(in text: String) -> String? {
        var customTitle: String?
        var aiTitle: String?
        for line in text.split(separator: "\n") where line.contains("custom-title") || line.contains("ai-title") {
            guard let object = json(line) else { continue }
            if let custom = object["customTitle"] as? String, !custom.isEmpty { customTitle = custom }
            if let ai = object["aiTitle"] as? String, !ai.isEmpty { aiTitle = ai }
        }
        return customTitle ?? aiTitle
    }

    private static func firstPrompt(in text: String) -> String? {
        for line in text.split(separator: "\n") where line.contains("\"type\":\"user\"") {
            guard let object = json(line),
                  let message = object["message"] as? [String: Any],
                  let content = message["content"] as? String else { continue }
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("<") { continue }
            let firstLine = trimmed.split(separator: "\n").first.map(String.init) ?? trimmed
            return String(firstLine.prefix(60))
        }
        return nil
    }

    private static func firstValue(of key: String, in text: String) -> String? {
        for line in text.split(separator: "\n") where line.contains("\"\(key)\"") {
            if let value = json(line)?[key] as? String { return value }
        }
        return nil
    }

    // MARK: - Codex

    private func refreshCodexIndexIfNeeded() {
        guard Date().timeIntervalSince(codexIndexedAt) > 60 else { return }
        codexIndexedAt = Date()

        let codex = home.appendingPathComponent(".codex")
        var titles: [String: String] = [:]
        let indexText = Self.readTail(of: codex.appendingPathComponent("session_index.jsonl"), bytes: 1024 * 1024)
        for line in indexText.split(separator: "\n") {
            if let object = Self.json(line), let id = object["id"] as? String, let name = object["thread_name"] as? String {
                titles[id] = name
            }
        }

        var index: [String: (session: AgentSession, modified: Date)] = [:]
        let sessionsRoot = codex.appendingPathComponent("sessions")
        let cutoff = Date().addingTimeInterval(-3 * 24 * 60 * 60)
        guard let enumerator = FileManager.default.enumerator(at: sessionsRoot, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else { return }
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  modified > cutoff else { continue }
            let head = Self.readHead(of: url, bytes: 64 * 1024)
            guard let first = head.split(separator: "\n").first,
                  let object = Self.json(first),
                  let payload = object["payload"] as? [String: Any],
                  let id = payload["id"] as? String,
                  let cwd = payload["cwd"] as? String else { continue }
            if let existing = index[cwd], existing.modified > modified { continue }
            let started = (payload["timestamp"] as? String).flatMap { Self.isoFormatter.date(from: $0) }
            let session = AgentSession(kind: .codex, id: id, title: titles[id], transcript: url, startedAt: started, directory: cwd)
            index[cwd] = (session, modified)
        }
        codexIndex = index.mapValues(\.session)
    }

    /// A Codex turn runs from `task_started` to `task_complete` or `turn_aborted`.
    /// Only re-read when the log changes.
    private func codexIsWorking(_ transcript: URL) -> Bool {
        guard let modified = try? transcript.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              Date().timeIntervalSince(modified) < Self.codexStaleAfter else { return false }
        if let cached = codexWorking[transcript], cached.modified == modified { return cached.working }
        let working = Self.codexTurnIsOpen(Self.readTail(of: transcript, bytes: 256 * 1024))
        codexWorking[transcript] = (modified, working)
        return working
    }

    /// With no turn event in the tail, a recently written log is mid-turn.
    static func codexTurnIsOpen(_ text: String) -> Bool {
        let markers = ["\"task_started\"", "\"task_complete\"", "\"turn_aborted\""]
        for line in text.split(separator: "\n").reversed()
        where line.contains("\"event_msg\"") && markers.contains(where: line.contains) {
            guard let payload = json(line)?["payload"] as? [String: Any] else { continue }
            switch payload["type"] as? String {
            case "task_started": return true
            case "task_complete", "turn_aborted": return false
            default: continue
            }
        }
        return true
    }

    // MARK: - File helpers

    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static func json<S: StringProtocol>(_ line: S) -> [String: Any]? {
        guard let data = line.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func readHead(of url: URL, bytes: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: bytes)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    private static func readTail(of url: URL, bytes: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let offset = size > UInt64(bytes) ? size - UInt64(bytes) : 0
        try? handle.seek(toOffset: offset)
        let data = (try? handle.readToEnd()) ?? Data()
        var text = String(decoding: data, as: UTF8.self)
        // Drop the partial first line when we started mid-file.
        if offset > 0, let newline = text.firstIndex(of: "\n") { text = String(text[text.index(after: newline)...]) }
        return text
    }
}
