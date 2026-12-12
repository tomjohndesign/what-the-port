import Foundation

/// The saved Claude Code token and whether a hand-over can use it. A token
/// the cloud won't accept would stop every chat for nothing, so it's checked
/// before anything moves.
enum ClaudeToken {
    enum State: Equatable {
        case missing
        /// Not a whole token, such as one cut short when it was pasted.
        case damaged
        /// Claude Code in the cloud said it isn't valid any more.
        case rejected
        case ready

        var problem: CloudError? {
            switch self {
            case .missing: return .missingClaudeToken
            case .damaged: return .damagedClaudeToken
            case .rejected: return .rejectedClaudeToken
            case .ready: return nil
            }
        }
    }

    static func read() -> String? { CloudKeychain.read(.claude).flatMap(clean) }

    /// A token pasted from a narrow terminal has a line break where the window
    /// wrapped it. Claude Code refuses it like that, so spaces and breaks go.
    static func clean(_ saved: String) -> String? {
        let token = String(saved.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        return CloudSetup.isClaudeToken(token) && token.unicodeScalars.allSatisfy(allowed.contains) ? token : nil
    }

    /// Snapshot mode only: shown instead of reading the Keychain, which would
    /// ask for permission in a build macOS hasn't seen before.
    @MainActor static var preview: State?

    @MainActor private static var checked: (savedAt: Date, isWhole: Bool)?

    /// Decrypts the token only once for each one saved, since Settings asks
    /// every few seconds.
    @MainActor static var state: State {
        if let preview { return preview }
        guard let savedAt = CloudKeychain.savedAt(.claude) else { return .missing }
        if checked?.savedAt != savedAt { checked = (savedAt, read() != nil) }
        guard checked?.isWhole == true else { return .damaged }
        return UserDefaults.standard.double(forKey: Preferences.cloudRejectedToken) == savedAt.timeIntervalSince1970 ? .rejected : .ready
    }

    /// Remembers that the cloud refused the current token. Saving a new one clears it.
    @MainActor static func reject() {
        guard let savedAt = CloudKeychain.savedAt(.claude) else { return }
        UserDefaults.standard.set(savedAt.timeIntervalSince1970, forKey: Preferences.cloudRejectedToken)
    }
}
