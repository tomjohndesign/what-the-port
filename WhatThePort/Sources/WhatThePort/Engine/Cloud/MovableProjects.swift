import Foundation

/// A Git repository on this Mac with Claude Code sessions working in it, which
/// can move to the cloud. Everything working in a project moves together, since
/// the sessions share its files.
struct MovableProject: Identifiable, Equatable {
    struct Session: Equatable, Identifiable {
        let id: String
        let title: String?
    }

    let root: String
    let sessions: [Session]

    var id: String { root }
    var name: String { (root as NSString).lastPathComponent }
}

/// Keeps the list of projects that can move, for the popover. Refreshed only
/// while the popover is open.
@MainActor
final class MovableProjects: ObservableObject {
    static let shared = MovableProjects()

    @Published private(set) var projects: [MovableProject] = []
    /// Whether the cloud has been set up. Without a Claude Code token nothing
    /// can move, so the popover doesn't offer it.
    @Published private(set) var isSetUp = false

    private var roots: [String: String] = [:]
    private var titles: [String: (title: String?, readAt: Date)] = [:]

    func refresh() async {
        let knownRoots = roots, knownTitles = titles
        let found = await Task.detached { () -> (Bool, [MovableProject], [String: String], [String: (title: String?, readAt: Date)]) in
            guard CloudKeychain.has(.claude) else { return (false, [], knownRoots, knownTitles) }
            var roots = knownRoots, titles = knownTitles
            let live = LiveAgentSessions.claude().filter { $0.harness.canMove && $0.busy }
            let projects = Self.byRoot(live, known: &roots).map { root, sessions in
                MovableProject(root: root, sessions: sessions.map { session in
                    // Reading a title means reading the end of the conversation, so keep it for a while.
                    if titles[session.sessionID].map({ Date().timeIntervalSince($0.readAt) > 30 }) ?? true {
                        let transcript = ClaudeTranscripts.transcript(for: session.sessionID, directory: session.directory)
                        titles[session.sessionID] = (transcript.flatMap { AgentSessionResolver.claudeTitle(of: $0) }, Date())
                    }
                    return .init(id: session.sessionID, title: titles[session.sessionID]?.title ?? session.name)
                })
            }
            return (true, projects.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }, roots, titles)
        }.value
        (roots, titles) = (found.2, found.3)
        if isSetUp != found.0 { isSetUp = found.0 }
        if projects != found.1 { projects = found.1 }
    }

    /// Snapshot mode only.
    func showSnapshotPreview(_ projects: [MovableProject]) {
        isSetUp = true
        self.projects = projects
    }

    /// Groups sessions by the repository they're in, leaving out those outside one.
    nonisolated static func byRoot(_ live: [LiveClaudeSession]) -> [String: [LiveClaudeSession]] {
        var known: [String: String] = [:]
        return byRoot(live, known: &known)
    }

    nonisolated private static func byRoot(_ live: [LiveClaudeSession], known: inout [String: String]) -> [String: [LiveClaudeSession]] {
        var groups: [String: [LiveClaudeSession]] = [:]
        for session in live {
            guard let root = known[session.directory] ?? (try? ProjectSnapshot.root(of: session.directory)) else { continue }
            known[session.directory] = root
            groups[root, default: []].append(session)
        }
        return groups
    }
}
