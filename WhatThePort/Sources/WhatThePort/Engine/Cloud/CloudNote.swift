import AppKit

/// What happened to one conversation the cloud hand-over moved, or stopped
/// and couldn't move. Shown as a notification and a card in the popover until
/// it's opened or dismissed, so nothing stops without saying so.
struct CloudNote: Codable, Equatable, Identifiable {
    enum Kind: String, Codable {
        /// Back from the cloud, finished or still working.
        case returned
        /// Back, but Claude hit an error there, such as a token that isn't accepted.
        case failedInCloud
        /// Stopped on the Mac to move, but never left.
        case couldNotMove
    }

    var id: String { sessionID }
    let sessionID: String
    let project: String
    let title: String?
    let directory: String
    let harness: AgentHarness
    let conductorChat: ConductorChat?
    let kind: Kind
    /// The last thing Claude said in the cloud, or why the move failed.
    let message: String?
    /// Where the cloud's changes are; nil when it never got there.
    let changes: String?
    /// Short summary of the cloud's changes for compact popover rows.
    var shortChanges: String? = nil
    /// The message that carries the conversation on.
    let prompt: String
    /// Already open again in a terminal, with the prompt sent.
    let reopened: Bool
    var date = Date()

    var headline: String {
        switch kind {
        case .returned: return L10n.format("%@ is back from the cloud", project)
        case .failedInCloud: return L10n.format("Claude stopped with an error in the cloud: %@", project)
        case .couldNotMove: return L10n.format("%@ couldn't move to the cloud", project)
        }
    }

    /// The message without Markdown, which notifications would show as typed.
    var plainMessage: String? {
        guard let message else { return nil }
        let lines = message.split(separator: "\n").map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let text = trimmed.drop { $0 == "#" || $0 == ">" }.trimmingCharacters(in: .whitespaces)
            return (try? AttributedString(markdown: text)).map { String($0.characters) } ?? text
        }
        let joined = lines.filter { !$0.isEmpty && !$0.hasPrefix("```") }.joined(separator: " ")
        return joined.isEmpty ? nil : joined
    }

    /// Opening a Conductor chat or a closed terminal session carries it on;
    /// one that's already open needs nothing.
    var canOpen: Bool { harness == .conductor || !reopened }

    /// Copies the message for a Conductor chat and opens that chat, since
    /// another app can't send one. A terminal session opens with it sent.
    @MainActor
    func open() {
        guard harness == .conductor else {
            if !reopened { CloudHandoverCenter.reopen(sessionID: sessionID, directory: directory, harness: harness, prompt: prompt) }
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        if let url = conductorChat?.url, NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
            NSWorkspace.shared.open(url)
        } else if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.conductor.app") {
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}

extension ProjectSnapshot.Outcome {
    /// Where the cloud's changes ended up, in a sentence.
    var summary: String {
        switch self {
        case .unchanged: return L10n.text("No files changed.")
        case .applied(let files): return L10n.format("Files changed: %d. They're in your project as uncommitted changes.", files)
        case .branch(let name, let files):
            return L10n.format("You edited the project meanwhile, so the cloud's changes are on branch %1$@. Files changed: %2$d.", name, files)
        }
    }

    /// Compact change summary for a single-line popover caption.
    var shortSummary: String {
        switch self {
        case .unchanged: return L10n.text("No changes")
        case .applied(let files): return L10n.format("Files changed: %d", files)
        case .branch(let name, let files): return "\(name) · \(L10n.format("Files changed: %d", files))"
        }
    }
}
