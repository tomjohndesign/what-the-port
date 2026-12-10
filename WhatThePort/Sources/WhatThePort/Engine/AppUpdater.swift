import AppKit
import Combine
import CryptoKit
import Sparkle

/// Owns one updater for the app's lifetime. Sparkle persists preferences and
/// handles scheduling, signature verification, installation and relaunching.
///
/// Sparkle installs a downloaded update when the app quits, and a menu bar app
/// rarely quits, so copies used to stay on old builds for weeks. Once an update
/// is ready, a notification offers to restart now, and the app installs it by
/// itself the next time the Mac is idle or locked and the app isn't in use.
/// A release marked urgent, such as a security fix, installs within minutes.
@MainActor
final class AppUpdater: NSObject, ObservableObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    static let shared = AppUpdater()

    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var automaticallyChecksForUpdates = false
    @Published private(set) var automaticallyDownloadsUpdates = false
    @Published private(set) var lastUpdateCheckDate: Date?
    @Published private(set) var unavailableReason: String?

    private var controller: SPUStandardUpdaterController?
    private var ready: ReadyUpdate?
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
            checkAfterInstalling()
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

    /// A downloaded update, waiting for a good moment to install.
    private struct ReadyUpdate {
        let version: String
        let build: String
        /// Sparkle's handler that installs the update and relaunches.
        let install: () -> Void
        /// Since when it has been urgent and free to install: from the start, or
        /// once a newer urgent release is out. Nil for an ordinary update.
        var urgentSince: Date?
        var announcedUrgent = false
        /// Someone chose Restart now.
        var requested = false
        /// When the update feed was last read.
        var feedReadAt = Date()
    }

    /// Called when automatic updates have downloaded an update that would
    /// otherwise wait for the app to quit. Returning true takes over: Sparkle
    /// still installs on quit, and the handler installs and relaunches sooner.
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        let update = ReadyUpdate(version: item.displayVersionString, build: item.versionString,
                                 install: immediateInstallHandler, urgentSince: item.isCriticalUpdate ? Date() : nil)
        MainActor.assumeIsolated { updateIsReady(update) }
        return true
    }

    private func updateIsReady(_ update: ReadyUpdate) {
        ready = update
        if isGoodMoment {
            installUpdate()
            return
        }
        if update.urgentSince == nil {
            AlertCenter.shared.announceUpdate(version: update.version)
        } else {
            announceIfUrgent()
        }
        watchForIdle()
    }

    /// Restart now, from the notification. If work is on its way to or from the
    /// cloud, this restarts once it arrives. Does nothing until an update is ready.
    func restartToUpdate() {
        ready?.requested = true
        installIfGoodMoment()
    }

    private func installUpdate() {
        guard let ready else { return }
        stopWatchingForIdle()
        AlertCenter.shared.clearUpdateAnnouncement()
        UserDefaults.standard.set(true, forKey: Self.checkAfterInstallingKey)
        ready.install()
    }

    private func watchForIdle() {
        guard idleTimer == nil else { return }
        idleTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            MainActor.assumeIsolated { AppUpdater.shared.reconsider() }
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
        if isGoodMoment { installUpdate() }
    }

    /// Every minute while an update waits.
    private func reconsider() {
        let held = !installsAutomatically || CloudHandoverCenter.shared.isHandingOver
        let since = UpdateTiming.urgentSince(ready?.urgentSince, held: held, now: Date())
        ready?.urgentSince = since
        if isGoodMoment {
            installUpdate()
        } else {
            announceIfUrgent()
            lookForNewerUrgentRelease()
        }
    }

    private var isGoodMoment: Bool {
        guard let ready else { return false }
        let cloud = CloudHandoverCenter.shared
        return UpdateTiming.shouldInstall(
            requested: ready.requested, automatic: installsAutomatically,
            workMoving: cloud.isMovingWork, workInCloud: cloud.isHandingOver,
            urgentFor: ready.urgentSince.map { Date().timeIntervalSince($0) },
            idleFor: Self.idleSeconds, screenLocked: Self.screenLocked, appInUse: Self.appInUse
        )
    }

    /// Off once either setting is turned off, even if an update already waits.
    /// That one then installs from the notification or when the app quits.
    private var installsAutomatically: Bool {
        guard let updater = controller?.updater else { return false }
        return updater.automaticallyChecksForUpdates && updater.automaticallyDownloadsUpdates
    }

    /// It can't install soon during a hand-over, so this waits for that to finish.
    private func announceIfUrgent() {
        guard let update = ready, update.urgentSince != nil, !update.announcedUrgent, installsAutomatically,
              !CloudHandoverCenter.shared.isHandingOver else { return }
        ready?.announcedUrgent = true
        AlertCenter.shared.announceUpdate(version: update.version, urgent: true)
    }

    // MARK: - Urgent releases behind a waiting update

    /// Sparkle stops checking while an update waits to install, so an ordinary
    /// one could hide a newer urgent release for as long as the Mac is in use.
    /// Read the feed as often as Sparkle would have. If an urgent release is
    /// out, install the waiting update on the urgent timing: the relaunched app
    /// checks straight away and finds it.
    private func lookForNewerUrgentRelease() {
        guard let update = ready, update.urgentSince == nil, installsAutomatically,
              let updater = controller?.updater, let feed = updater.feedURL,
              let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              Date().timeIntervalSince(update.feedReadAt) >= updater.updateCheckInterval else { return }
        ready?.feedReadAt = Date()
        var request = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpShouldHandleCookies = false
        request.setValue(updater.userAgentString, forHTTPHeaderField: "User-Agent")
        Task {
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  UpdateFeed.hasUrgentRelease(after: update.build, in: data, publicKey: key) else { return }
            ready?.urgentSince = Date()
            reconsider()
        }
    }

    private static let checkAfterInstallingKey = "updates.checkAfterInstalling"

    /// Sparkle counts installing as a check, though the feed was last read when
    /// the update downloaded. Look again after relaunching, once Sparkle's
    /// installer has had time to quit.
    private func checkAfterInstalling() {
        guard UserDefaults.standard.bool(forKey: Self.checkAfterInstallingKey) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
            MainActor.assumeIsolated {
                UserDefaults.standard.removeObject(forKey: Self.checkAfterInstallingKey)
                guard let updater = self.controller?.updater, updater.automaticallyChecksForUpdates,
                      !updater.sessionInProgress else { return }
                updater.checkForUpdatesInBackground()
            }
        }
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
    /// Whether to install now. Nothing interrupts work moving to or from the
    /// cloud. Work already there comes back when the app relaunches, so only
    /// someone choosing Restart now does that.
    static func shouldInstall(requested: Bool, automatic: Bool, workMoving: Bool, workInCloud: Bool, urgentFor waited: TimeInterval?,
                              idleFor idle: TimeInterval, screenLocked: Bool, appInUse: Bool) -> Bool {
        if workMoving { return false }
        if requested { return true }
        guard automatic, !workInCloud else { return false }
        if let waited { return canInstallUrgent(waited: waited, idleFor: idle, screenLocked: screenLocked, appInUse: appInUse) }
        return canInstall(idleFor: idle, screenLocked: screenLocked, appInUse: appInUse)
    }

    /// Ten minutes without input means nobody is looking at the menu bar.
    static let idleThreshold: TimeInterval = 10 * 60

    /// A locked screen means nobody is there, even if a window was left open.
    /// Otherwise wait until the Mac is idle and none of the app's windows is open.
    static func canInstall(idleFor idle: TimeInterval, screenLocked: Bool, appInUse: Bool) -> Bool {
        screenLocked || (!appInUse && idle >= idleThreshold)
    }

    /// An urgent update may install over an open window after this long without input.
    static let urgentIdleThreshold: TimeInterval = 60
    /// Nor does a window that stays in use hold an urgent update back longer than this.
    static let urgentLimit: TimeInterval = 5 * 60

    /// Time spent held back by a hand-over or the settings doesn't count towards
    /// the limit, so an open window still gets its short wait afterwards.
    static func urgentSince(_ since: Date?, held: Bool, now: Date) -> Date? {
        since != nil && held ? now : since
    }

    /// An urgent update installs straight away unless one of the app's windows
    /// is open, which gets a short wait.
    static func canInstallUrgent(waited: TimeInterval, idleFor idle: TimeInterval, screenLocked: Bool,
                                 appInUse: Bool) -> Bool {
        screenLocked || !appInUse || idle >= urgentIdleThreshold || waited >= urgentLimit
    }
}

/// Reads the update feed while Sparkle can't, trusting only what its signature covers.
enum UpdateFeed {
    /// Whether the feed has a release that's urgent for copies on `build`. The
    /// marker names the last urgent build, and copies older than it need it.
    static func hasUrgentRelease(after build: String, in feed: Data, publicKey: String) -> Bool {
        guard let content = signedContent(of: feed, publicKey: publicKey),
              let xml = try? XMLDocument(data: content, options: .nodeLoadExternalEntitiesNever),
              let markers = try? xml.nodes(forXPath: "//item/*[name()='sparkle:criticalUpdate']/@*[name()='sparkle:version']")
        else { return false }
        return markers.contains {
            SUStandardVersionComparator.default.compareVersion(build, toVersion: $0.stringValue ?? "") == .orderedAscending
        }
    }

    /// Sparkle signs everything before the comment it adds at the end of the feed.
    private static func signedContent(of feed: Data, publicKey: String) -> Data? {
        guard let comment = feed.range(of: Data("<!-- sparkle-signatures:\n".utf8), options: .backwards),
              let line = String(decoding: feed[comment.upperBound...], as: UTF8.self)
                  .split(separator: "\n").first(where: { $0.hasPrefix("edSignature:") }),
              let signature = Data(base64Encoded: line.dropFirst("edSignature:".count).trimmingCharacters(in: .whitespaces)),
              let keyData = Data(base64Encoded: publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else { return nil }
        let content = Data(feed[..<comment.lowerBound])
        return key.isValidSignature(signature, for: content) ? content : nil
    }
}
