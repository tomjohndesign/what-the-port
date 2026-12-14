import AppKit
import UserNotifications

/// Watches scans for servers that need attention and posts notifications with
/// Details / Stop / Snooze actions. Each alert fires once and re-arms only after
/// the condition clears, so a server hovering around the threshold doesn't nag.
@MainActor
final class AlertCenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AlertCenter()

    private enum Kind: String { case memory, leak }
    private enum Action {
        static let category = "server-alert"
        static let details = "details"
        static let stop = "stop"
        static let snooze = "snooze"
        static let tipCategory = "tip-reminder"
        static let tip = "tip"
        static let share = "share"
        static let updateCategory = "update-ready"
        static let restart = "restart"
    }

    /// How long a server must stay over the threshold before we alert.
    private let sustainFor: TimeInterval = 30

    private weak var monitor: ServerMonitor?
    /// Opens Settings. Set by the menu bar label, which has SwiftUI's openWindow.
    var openSettings: (() -> Void)?
    private var fired: [String: Set<Kind>] = [:]
    private var overSince: [String: Date] = [:]
    private var snoozedUntil: [Int: Date] = [:]
    private var knownPorts: Set<Int>?

    /// Notifications need a real app bundle; `swift run` and snapshot mode don't have one.
    private var isAvailable: Bool { Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app" }

    func start(monitor: ServerMonitor) {
        self.monitor = monitor
        guard isAvailable else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let actions = [
            UNNotificationAction(identifier: Action.details, title: L10n.text("Details"), options: [.foreground]),
            UNNotificationAction(identifier: Action.stop, title: L10n.text("Stop"), options: [.destructive]),
            UNNotificationAction(identifier: Action.snooze, title: L10n.text("Snooze"), options: []),
        ]
        let tipActions = [
            UNNotificationAction(identifier: Action.tip, title: L10n.text("Tip jar"), options: [.foreground]),
            UNNotificationAction(identifier: Action.share, title: L10n.text("Share"), options: [.foreground]),
        ]
        let updateActions = [
            UNNotificationAction(identifier: Action.restart, title: L10n.text("Restart now"), options: []),
        ]
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Action.category, actions: actions, intentIdentifiers: []),
            UNNotificationCategory(identifier: Action.tipCategory, actions: tipActions, intentIdentifiers: []),
            UNNotificationCategory(identifier: Action.updateCategory, actions: updateActions, intentIdentifiers: []),
        ])
        // Before onboarding, the Leaks step asks with context instead.
        guard UserDefaults.standard.bool(forKey: Preferences.onboarded) else { return }
        Task {
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .notDetermined else { return }
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
    }

    func evaluate(_ servers: [Server], threshold: UInt64) {
        let defaults = UserDefaults.standard
        let now = Date()
        var liveKeys = Set<String>()

        for server in servers where server.getsAlerts {
            let key = server.identityKey
            liveKeys.insert(key)
            // Frozen servers can't grow, and pausing is already a response to the alert.
            if server.isPaused { continue }
            var kinds = fired[key] ?? []

            // Memory over threshold, sustained. Re-arm below 90% to avoid flapping.
            if server.memory >= threshold {
                let since = overSince[key] ?? now
                overSince[key] = since
                if now.timeIntervalSince(since) >= sustainFor, !kinds.contains(.memory) {
                    kinds.insert(.memory)
                    post(server, kind: .memory,
                         title: L10n.format(":%d %@ is using %@", server.port, server.project.name, Format.bytesString(server.memory)),
                         body: L10n.format("That's over your %@ GB alert. %@", MemoryChart.trim(Double(threshold) / Format.gigabyte), context(for: server)))
                }
            } else if Double(server.memory) < Double(threshold) * 0.9 {
                overSince[key] = nil
                kinds.remove(.memory)
            }

            // Fast growth that has held for 30 seconds, so a build step's spike
            // doesn't count. Re-arm once growth drops back under half the trigger.
            if defaults.bool(forKey: Preferences.leakWarnings), server.isLeaking(), !kinds.contains(.leak) {
                kinds.insert(.leak)
                let window = server.history.first.map { L10n.duration(now.timeIntervalSince($0.time)) } ?? L10n.text("10 min")
                post(server, kind: .leak,
                     title: L10n.format(":%d %@ is growing fast", server.port, server.project.name),
                     body: L10n.format("%@ grew %@ in %@ and is now using %@.", server.project.framework ?? L10n.text("It"), Format.bytesString(UInt64(max(server.memoryGrowth, 0))), window, Format.bytesString(server.memory)))
            } else if server.memoryGrowth < 250_000_000 {
                kinds.remove(.leak)
            }

            fired[key] = kinds
        }

        fired = fired.filter { liveKeys.contains($0.key) }
        overSince = overSince.filter { liveKeys.contains($0.key) }
        snoozedUntil = snoozedUntil.filter { $0.value > now }
        announceStartStop(servers)
    }

    // MARK: - Posting

    private func post(_ server: Server, kind: Kind, title: String, body: String) {
        guard isAvailable else { return }
        if let until = snoozedUntil[server.port], until > Date() { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.categoryIdentifier = Action.category
        content.threadIdentifier = "port-\(server.port)"
        content.userInfo = ["port": server.port]
        let request = UNNotificationRequest(identifier: "\(kind.rawValue)-\(server.identityKey)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
        Usage.record(.memoryAlert)
    }

    private func announceStartStop(_ servers: [Server]) {
        let ports = Set(servers.map(\.port))
        defer { knownPorts = ports }
        guard let known = knownPorts, isAvailable, UserDefaults.standard.bool(forKey: Preferences.startStop) else { return }
        for server in servers where !known.contains(server.port) {
            let content = UNMutableNotificationContent()
            content.title = L10n.format(":%d %@ started", server.port, server.project.name)
            content.body = context(for: server)
            content.userInfo = ["port": server.port]
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "start-\(server.port)", content: content, trigger: nil))
        }
        for port in known.subtracting(ports) {
            let content = UNMutableNotificationContent()
            content.title = L10n.format(":%d stopped", port)
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "stop-\(port)", content: content, trigger: nil))
        }
    }

    /// Clean up: "3 servers can be cleaned up" (Ask) or "Stopped 3 servers" (Automatic).
    func announceCleanUp(_ servers: [Server], stopped: Bool) {
        guard isAvailable, !servers.isEmpty else { return }
        let content = UNMutableNotificationContent()
        let names = servers.map { ":\($0.port) \($0.project.name)" }.joined(separator: ", ")
        let count = L10n.format("%d %@", servers.count, L10n.counted("server", "servers", count: servers.count))
        content.title = stopped ? L10n.format("Stopped %@", count) : L10n.format("%@ can be cleaned up", count)
        content.body = names + " · " + Format.bytesString(servers.reduce(0) { $0 + $1.memory }) + (stopped ? L10n.text(" freed") : "")
        if servers.count == 1 { content.userInfo = ["port": servers[0].port] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "cleanup-\(Date().timeIntervalSince1970)", content: content, trigger: nil))
    }

    /// Cloud: sessions left for the cloud as the lid closed.
    func announceHandover(count: Int, provider: String, byHand: Bool) {
        guard isAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = L10n.format("Claude Code moved to %@", provider)
        content.body = byHand ? L10n.format("Sessions working in the cloud: %d. Bring them back from WhatThePort.", count)
                              : L10n.format("Sessions working in the cloud: %d. Open the lid to bring them back.", count)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "cloud-handover", content: content, trigger: nil))
    }

    /// Cloud: the lid closed on working sessions, but setup isn't finished.
    func announceHandoverBlocked(_ reason: String) {
        guard isAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = L10n.text("Claude Code stayed on your Mac")
        content.body = reason
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "cloud-blocked", content: content, trigger: nil))
    }

    /// Cloud: a conversation came back, or was stopped and couldn't move.
    /// Clicking it opens the conversation, like its card in the popover.
    func announce(_ note: CloudNote) {
        guard isAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = note.headline
        if let title = note.title { content.subtitle = title }
        // What to do comes first: macOS cuts long notifications short.
        var lines: [String] = []
        if note.harness == .conductor { lines.append(L10n.text("Click to open the chat, then paste to carry on.")) }
        if let message = note.plainMessage { lines.append(message.count > 160 ? message.prefix(160).trimmingCharacters(in: .whitespaces) + "…" : message) }
        if let changes = note.changes { lines.append(changes) }
        content.body = lines.joined(separator: "\n")
        content.userInfo = ["announcement": "cloud-note", "note": note.id]
        content.threadIdentifier = "cloud"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "cloud-note-\(note.id)", content: content, trigger: nil))
    }

    /// Cloud: the lid opened but a project's work couldn't be fetched yet.
    func announceReturnFailed(project: String, reason: String) {
        guard isAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = L10n.text("Some work couldn't come back")
        content.body = "\(project): \(reason)"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "cloud-return-failed-\(project)", content: content, trigger: nil))
    }

    /// Tells people who updated to 2.5 about `wtp`, once. New installs meet it in
    /// onboarding instead, and clicking opens Settings, where it's installed.
    func announceTUI() {
        let defaults = UserDefaults.standard
        guard isAvailable, defaults.bool(forKey: Preferences.onboarded), !defaults.bool(forKey: Preferences.announcedTUI) else { return }
        defaults.set(true, forKey: Preferences.announcedTUI)
        Task {
            // Let launch after an update settle first.
            try? await Task.sleep(for: .seconds(3))
            let center = UNUserNotificationCenter.current()
            let status = await center.notificationSettings().authorizationStatus
            guard status == .authorized || status == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = L10n.text("WTP now has TUI")
            content.body = CommandLineTool.state == .installed
                ? L10n.text("Type wtp in any terminal to see and stop your servers.")
                : L10n.text("See and stop your servers from any terminal. Click to add the wtp command.")
            content.userInfo = ["announcement": "tui"]
            try? await center.add(UNNotificationRequest(identifier: "announcement-tui", content: content, trigger: nil))
        }
    }

    /// Asks for a tip or a share once a month, until a tip or the setting turns it
    /// off. The first month starts after onboarding, so new installs aren't asked straight away.
    func remindAboutTips() {
        guard isAvailable else { return }
        Task {
            while true {
                await postTipReminderIfDue()
                try? await Task.sleep(for: .seconds(60 * 60))
            }
        }
    }

    private func postTipReminderIfDue() async {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: Preferences.onboarded), defaults.bool(forKey: Preferences.tipReminder) else { return }
        let now = Date()
        guard let last = defaults.object(forKey: Preferences.tipReminded) as? Date else {
            defaults.set(now, forKey: Preferences.tipReminded)
            return
        }
        guard let due = Calendar.current.date(byAdding: .month, value: 1, to: last), now >= due else { return }
        defaults.set(now, forKey: Preferences.tipReminded)
        let center = UNUserNotificationCenter.current()
        let status = await center.notificationSettings().authorizationStatus
        guard status == .authorized || status == .provisional else { return }
        let content = UNMutableNotificationContent()
        content.title = L10n.text("Enjoying WTP?")
        content.body = L10n.text("Leave a tip in the tip jar, or share it with friends.")
        content.categoryIdentifier = Action.tipCategory
        content.userInfo = ["announcement": "tip"]
        try? await center.add(UNNotificationRequest(identifier: "announcement-tip", content: content, trigger: nil))
    }

    /// The tip jar's thank-you page opens whattheport://tipped. Stop asking.
    func recordTip() {
        UserDefaults.standard.set(false, forKey: Preferences.tipReminder)
        guard isAvailable else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["announcement-tip"])
    }

    /// An update has downloaded. Restarting installs it; otherwise the app
    /// installs it by itself when the Mac is next idle, or within minutes if
    /// it's urgent (AppUpdater).
    func announceUpdate(version: String, urgent: Bool = false) {
        guard isAvailable else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            let status = await center.notificationSettings().authorizationStatus
            guard status == .authorized || status == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = L10n.format("WhatThePort %@ is ready", version)
            content.body = urgent
                ? L10n.text("This is an important update. Restart now, or it installs by itself soon.")
                : L10n.text("Restart to update now, or it updates by itself the next time your Mac is idle.")
            content.categoryIdentifier = Action.updateCategory
            content.userInfo = ["announcement": "update"]
            try? await center.add(UNNotificationRequest(identifier: "announcement-update", content: content, trigger: nil))
        }
    }

    func clearUpdateAnnouncement() {
        guard isAvailable else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["announcement-update"])
    }

    /// Shows the share menu under the menu bar icon. When the menu bar is hiding
    /// the icon there's nothing to show it from, so copy the link instead.
    private func share() {
        NSApp.activate(ignoringOtherApps: true)
        if StatusItemOpener.isShowing, let button = StatusItemOpener.button {
            NSSharingServicePicker(items: [FeedbackLink.site]).show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(FeedbackLink.site.absoluteString, forType: .string)
        let content = UNMutableNotificationContent()
        content.title = L10n.text("Link copied")
        content.body = L10n.text("Paste it anywhere to share WhatThePort.")
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "share-copied", content: content, trigger: nil))
    }

    private func context(for server: Server) -> String {
        [server.project.listBranch, server.agent.map { L10n.format("%@ session", $0.kind.rawValue) }].compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let port = response.notification.request.content.userInfo["port"] as? Int
        let announcement = response.notification.request.content.userInfo["announcement"] as? String
        let noteID = response.notification.request.content.userInfo["note"] as? String
        let action = response.actionIdentifier
        Task { @MainActor in
            if announcement == "update" {
                // Restarting is the notification's only purpose, so a click on it restarts too.
                AppUpdater.shared.restartToUpdate()
            } else if announcement == "tip" {
                // The tip jar is the reminder's main action, so a click on it goes there too.
                if action == Action.share { self.share() } else { NSWorkspace.shared.open(FeedbackLink.tip) }
            } else if announcement == "cloud-note" {
                let cloud = CloudHandoverCenter.shared
                if let note = cloud.notes.first(where: { $0.id == noteID }), note.canOpen { cloud.open(note) } else { StatusItemOpener.open() }
            } else if announcement != nil {
                self.openSettings?()
            } else {
                self.handle(action: action, port: port)
            }
            completionHandler()
        }
    }

    private func handle(action: String, port: Int?) {
        guard let monitor else { return }
        guard let port else {
            StatusItemOpener.open()
            return
        }
        switch action {
        case Action.stop:
            if let server = monitor.server(port: port) {
                Usage.record(.stop)
                monitor.stop(server)
            }
        case Action.snooze:
            let minutes = UserDefaults.standard.integer(forKey: Preferences.snoozeMinutes)
            snoozedUntil[port] = Date().addingTimeInterval(TimeInterval(max(minutes, 1) * 60))
        default:
            // Details, or a click on the notification itself.
            monitor.pendingRoute = .detail(port: port)
            StatusItemOpener.open()
        }
    }
}

/// MenuBarExtra has no API to open its window, so find the status item button
/// and click it. Look in every window rather than a private window class:
/// macOS 27 draws the menu bar as one window instead of one per icon.
@MainActor
enum StatusItemOpener {
    /// Returns false when there's no icon to click.
    @discardableResult
    static func open() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        guard let button else { return false }
        button.performClick(nil)
        return true
    }

    /// Whether the icon is on screen. The menu bar can hide it: in its overflow
    /// on macOS 27, behind the notch, or when it's turned off in System
    /// Settings → Menu Bar.
    static var isShowing: Bool {
        guard let window = button?.window else { return false }
        return window.isVisible && window.occlusionState.contains(.visible)
    }

    static var button: NSStatusBarButton? {
        NSApp.windows.lazy.compactMap { findButton(in: $0.contentView) }.first
    }

    static func findButton(in view: NSView?) -> NSStatusBarButton? {
        guard let view else { return nil }
        if let button = view as? NSStatusBarButton { return button }
        for subview in view.subviews {
            if let button = findButton(in: subview) { return button }
        }
        return nil
    }
}
