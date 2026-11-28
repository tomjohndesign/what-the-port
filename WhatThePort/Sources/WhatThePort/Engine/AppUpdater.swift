import AppKit
import Combine
import Sparkle

/// Owns one updater for the app's lifetime. Sparkle persists preferences and
/// handles scheduling, signature verification, installation and relaunching.
///
/// Sparkle installs a downloaded update when the app quits, and a menu bar app
/// rarely quits, so copies used to stay on old builds for weeks. Once an update
/// is ready, a notification offers to restart now, and the app installs it by
/// itself the next time the Mac is idle or locked and the app isn't in use.
@MainActor
final class AppUpdater: NSObject, ObservableObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    static let shared = AppUpdater()

    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var automaticallyChecksForUpdates = false
    @Published private(set) var automaticallyDownloadsUpdates = false
    @Published private(set) var lastUpdateCheckDate: Date?
    @Published private(set) var unavailableReason: String?

    private var controller: SPUStandardUpdaterController?
    /// Sparkle's handler that installs the downloaded update and relaunches.
    private var installHandler: (() -> Void)?
    private var idleTimer: Timer?
    private var lockObserver: NSObjectProtocol?

    private override init() {
        super.init()
        guard !CommandLine.arguments.contains("--snapshot"),
              Bundle.main.bundleURL.pathExtension == "app" else {
            unavailableReason = L10n.text("Updates are available in the installed app.")
            return
        }
        guard let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              let url = URL(string: feed), url.scheme == "https", url.host != nil,
              let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              Data(base64Encoded: key)?.count == 32 else {
            unavailableReason = L10n.text("Automatic updates aren’t configured for this build.")
            return
        }

        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        self.controller = controller
        let updater = controller.updater
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
        updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automaticallyChecksForUpdates)
        updater.publisher(for: \.automaticallyDownloadsUpdates).assign(to: &$automaticallyDownloadsUpdates)
        updater.publisher(for: \.lastUpdateCheckDate).assign(to: &$lastUpdateCheckDate)
        do {
            try updater.start()
        } catch {
            unavailableReason = L10n.format("The updater couldn’t start: %@", error.localizedDescription)
        }
    }

    func checkForUpdates() {
        guard canCheckForUpdates else { return }
        NSApp.activate(ignoringOtherApps: true)
        controller?.checkForUpdates(nil)
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        controller?.updater.automaticallyChecksForUpdates = enabled
    }

    func setAutomaticallyDownloadsUpdates(_ enabled: Bool) {
        controller?.updater.automaticallyDownloadsUpdates = enabled
    }

    // MARK: - Installing without waiting for a quit

    /// Called when automatic updates have downloaded an update that would
    /// otherwise wait for the app to quit. Returning true takes over: Sparkle
    /// still installs on quit, and the handler installs and relaunches sooner.
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        let version = item.displayVersionString
        MainActor.assumeIsolated { updateIsReady(version: version, install: immediateInstallHandler) }
        return true
    }

    private func updateIsReady(version: String, install: @escaping () -> Void) {
        installHandler = install
        if Self.isGoodMoment {
            installUpdate()
            return
        }
        AlertCenter.shared.announceUpdate(version: version)
        watchForIdle()
    }

    /// Installs the downloaded update and relaunches. Does nothing until one is ready.
    func installUpdate() {
        guard let installHandler else { return }
        stopWatchingForIdle()
        AlertCenter.shared.clearUpdateAnnouncement()
        installHandler()
    }

    private func watchForIdle() {
        guard idleTimer == nil else { return }
        idleTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            MainActor.assumeIsolated { AppUpdater.shared.installIfGoodMoment() }
        }
        // Install as soon as the screen locks rather than at the next minute.
        lockObserver = DistributedNotificationCenter.default().addObserver(
            forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { AppUpdater.shared.installIfGoodMoment() }
        }
    }

    private func stopWatchingForIdle() {
        idleTimer?.invalidate()
        idleTimer = nil
        if let lockObserver { DistributedNotificationCenter.default().removeObserver(lockObserver) }
        lockObserver = nil
    }

    private func installIfGoodMoment() {
        if Self.isGoodMoment { installUpdate() }
    }

    private static var isGoodMoment: Bool {
        UpdateTiming.canInstall(idleFor: idleSeconds, screenLocked: screenLocked, appInUse: appInUse)
    }

    private static var screenLocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// Seconds since the last keyboard, mouse or trackpad input anywhere on the Mac.
    private static var idleSeconds: TimeInterval {
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    /// Whether any of the app's windows is open: the popover, Settings,
    /// onboarding or an update window. The menu bar's own windows don't count;
    /// there can be more than one, and not all of them hold the icon.
    private static var appInUse: Bool {
        NSApp.windows.contains { $0.isVisible && !$0.className.contains("StatusBarWindow") }
    }

    // Make update windows discoverable for this otherwise dockless app without
    // stealing focus when a scheduled update is found in the background.
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        MainActor.assumeIsolated {
            NSApp.setActivationPolicy(.regular)
            if !state.userInitiated { NSApp.dockTile.badgeLabel = "1" }
        }
    }

    nonisolated func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        MainActor.assumeIsolated { NSApp.dockTile.badgeLabel = nil }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        MainActor.assumeIsolated {
            NSApp.dockTile.badgeLabel = nil
            NSApp.setActivationPolicy(.accessory)
        }
    }
}

/// When a downloaded update may install and relaunch the app by itself.
enum UpdateTiming {
    /// Ten minutes without input means nobody is looking at the menu bar.
    static let idleThreshold: TimeInterval = 10 * 60

    /// A locked screen means nobody is there, even if a window was left open.
    /// Otherwise wait until the Mac is idle and none of the app's windows is open.
    static func canInstall(idleFor idle: TimeInterval, screenLocked: Bool, appInUse: Bool) -> Bool {
        screenLocked || (!appInUse && idle >= idleThreshold)
    }
}
