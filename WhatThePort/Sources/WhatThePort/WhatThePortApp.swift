import SwiftUI

@main
enum Main {
    @MainActor static func main() {
        // Run as `wtp` (a symlink to this binary) or with --tui for the terminal UI.
        if TerminalCommand.isRequested { TerminalCommand.run() }
        // Settings → Cloud → Get token pipes the new token in here.
        if CommandLine.arguments.contains("--save-claude-token") { CloudSetup.saveClaudeTokenFromStandardInput() }
        WhatThePortApp.main()
    }
}

struct WhatThePortApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    /// Not observed here: each window observes it, and an observed monitor would
    /// rebuild every scene, menu bar icon included, on every scan (issue #58).
    /// SwiftUI creates the App once, so a plain reference keeps it alive.
    private let monitor: ServerMonitor

    init() {
        FontLoader.registerBundledFonts()
        Preferences.register()
        // Initialize AppKit for snapshot mode without overriding its appearance.
        _ = NSApplication.shared
        let monitor = ServerMonitor()
        self.monitor = monitor
        if let index = CommandLine.arguments.firstIndex(of: "--snapshot-onboarding") {
            let directory = CommandLine.arguments.dropFirst(index + 1).first ?? FileManager.default.currentDirectoryPath
            SnapshotRenderer.runOnboarding(monitor: monitor, directory: directory)
        }
        if let index = CommandLine.arguments.firstIndex(of: "--snapshot") {
            let directory = CommandLine.arguments.dropFirst(index + 1).first ?? FileManager.default.currentDirectoryPath
            SnapshotRenderer.run(monitor: monitor, directory: directory)
        }
        _ = AppUpdater.shared
        AlertCenter.shared.start(monitor: monitor)
        AlertCenter.shared.announceTUI()
        AlertCenter.shared.remindAboutTips()
        HotKey.shared.setEnabled(UserDefaults.standard.bool(forKey: Preferences.hotkey))
        monitor.start()
        CloudHandoverCenter.shared.applySettings(launching: true)
        Usage.start()
    }

    var body: some Scene {
        MenuBarExtra {
            LocalizedView { PopoverRoot(monitor: monitor) }
        } label: {
            LocalizedView { MenuBarLabel(monitor: monitor, menuBar: monitor.menuBar) }
        }
        .menuBarExtraStyle(.window)

        Window(L10n.text("Settings"), id: "settings") {
            LocalizedView { SettingsView(monitor: monitor) }
        }
        .windowResizability(.contentSize)

        Window(L10n.text("Welcome to WhatThePort"), id: "onboarding") {
            LocalizedView { OnboardingContainer(monitor: monitor) }
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set once the menu bar icon appears, since only views can open windows.
    @MainActor static var openSettings: (() -> Void)?

    /// Handle whattheport:// links here, before SwiftUI, which would open a
    /// window for a URL no scene claims.
    @MainActor
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    @MainActor @objc
    private func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let string = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: string), url.scheme == "whattheport" else { return }
        if url.host == "tipped" { AlertCenter.shared.recordTip() }
    }

    /// Opening the app again (from Finder, Spotlight or Launchpad) opens the
    /// popover, or Settings when the menu bar is hiding the icon, so people
    /// who can't see it still reach the app.
    @MainActor
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if StatusItemOpener.isShowing {
            StatusItemOpener.open()
        } else if let openSettings = Self.openSettings {
            openSettings()
        }
        return false
    }
}

struct OnboardingContainer: View {
    @ObservedObject var monitor: ServerMonitor
    @Environment(\.dismissWindow) private var dismissWindow

    @AppStorage(Preferences.onboarded) private var onboarded = false

    var body: some View {
        // People updating from before usage sharing only see that step.
        OnboardingView(monitor: monitor, step: onboarded ? .usage : .welcome, usageOnly: onboarded,
                       close: { dismissWindow(id: "onboarding") })
    }
}

/// Redraws only when the icon would change. Each redraw makes WindowServer
/// log "_CGXPackagesSetWindowConstraints: Invalid window", so it mustn't
/// follow the monitor, which publishes on every scan (issue #58).
struct MenuBarLabel: View {
    let monitor: ServerMonitor
    @ObservedObject var menuBar: MenuBarIconState
    @AppStorage(Preferences.iconStyle) private var iconStyle = Preferences.IconStyle.colonCount.rawValue
    @AppStorage(Preferences.onboarded) private var onboarded = false
    @AppStorage(Preferences.usageAsked) private var usageAsked = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let count = menuBar.count
        let style = Preferences.IconStyle(rawValue: iconStyle) ?? .colonCount
        let (glyph, label): (DotGlyph, Int?) = {
            // With nothing running every style rests on the colon, since an unlit grid draws nothing.
            if count == 0 { return (.colon, nil) }
            if menuBar.needsAttention { return (.alert, style == .colon ? nil : count) }
            switch style {
            case .colon: return (.colon, nil)
            case .colonCount: return (.colon, count)
            case .count: return DotGlyph.digit(count).map { ($0, nil) } ?? (.colon, count)
            }
        }()
        Image(nsImage: MenuBarIcon.image(glyph: glyph, count: label))
            .accessibilityLabel(count == 0 ? L10n.text("WhatThePort, no servers") : L10n.format("WhatThePort, %d servers", count))
            .task {
                let openSettings = {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "settings")
                }
                AppDelegate.openSettings = openSettings
                StatusItemMenu.install(monitor: monitor, openSettings: openSettings)
                AlertCenter.shared.openSettings = openSettings
                // First launch: show onboarding once. After updating, ask about usage once.
                guard !onboarded || !usageAsked, Bundle.main.bundleURL.pathExtension == "app" else { return }
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "onboarding")
            }
    }
}
