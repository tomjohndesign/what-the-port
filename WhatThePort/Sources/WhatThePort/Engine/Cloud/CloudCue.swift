import AppKit

/// A short, bright three-note chime, and a tap on the trackpad, as sessions
/// leave for the cloud and as their work comes back, so closing the lid feels
/// like something happened. The leaving chime plays as the lid passes the start angle,
/// while the Mac can still make a sound. The trackpad only taps under a finger
/// that's touching it, so it adds to the chime rather than replacing it.
///
/// The sounds are synthesized by `scripts/make-cloud-sounds.mjs`.
@MainActor
enum CloudCue {
    enum Kind: String, CaseIterable {
        case leaving = "cloud-leave"
        case back = "cloud-return"

        /// SwiftPM flattens `Resources/Sounds` into the bundle's top level.
        nonisolated var url: URL? {
            L10n.resourceBundle.url(forResource: rawValue, withExtension: "wav")
        }
    }

    private static var sounds: [Kind: NSSound] = [:]

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: Preferences.cloudSound) }

    /// `always` plays it whatever Settings says, for the rehearsal.
    static func play(_ kind: Kind, always: Bool = false) {
        guard always || isEnabled else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        guard let sound = sound(kind) else { return }
        sound.stop()
        sound.play()
    }

    private static func sound(_ kind: Kind) -> NSSound? {
        if let sound = sounds[kind] { return sound }
        guard let url = kind.url, let sound = NSSound(contentsOf: url, byReference: true) else { return nil }
        sound.volume = 0.6
        sounds[kind] = sound
        return sound
    }
}
