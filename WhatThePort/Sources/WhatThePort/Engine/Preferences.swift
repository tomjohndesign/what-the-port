import Foundation

/// UserDefaults keys and defaults for every setting. Views bind with
/// `@AppStorage(Preferences.x)`, the engine reads through `Preferences.value`.
enum Preferences {
    // General
    static let language = "general.language"
    static let iconStyle = "general.iconStyle"
    static let editor = "general.editor"
    static let terminal = "general.terminal"
    static let hotkey = "general.hotkey"
    static let scanInterval = "general.scanInterval"
    static let onboarded = "general.onboarded"
    static let shareUsage = "general.shareUsage"
    /// Set once the usage step has been shown, in onboarding or after updating.
    static let usageAsked = "general.usageAsked"
    /// Set once people know about `wtp`: from onboarding, or the 2.5 update notification.
    static let announcedTUI = "general.announcedTUI"
    static let serverSort = "servers.sort"

    // Support
    /// The monthly tip reminder. Tipping turns it off: the tip jar's thank-you page opens whattheport://tipped.
    static let tipReminder = "support.tipReminder"
    /// When the monthly tip reminder last went out, or when its first month began.
    static let tipReminded = "support.tipReminded"

    // Alerts
    static let thresholdGB = "alerts.thresholdGB"
    static let leakWarnings = "alerts.leakWarnings"
    static let snoozeMinutes = "alerts.snoozeMinutes"
    static let startStop = "alerts.startStop"

    // Clean up
    static let cleanUpMode = "cleanup.mode"
    static let cleanUpNotify = "cleanup.notify"
    static let cleanUpDeletedWorktree = "cleanup.deletedWorktree"
    static let cleanUpIdleHours = "cleanup.idleHours"
    static let cleanUpRunningDays = "cleanup.runningDays"
    static let protectedProcesses = "cleanup.protected"
    static let forceQuitSeconds = "cleanup.forceQuitSeconds"

    // Integrations
    static let linkClaude = "integrations.claude"
    static let linkCodex = "integrations.codex"
    static let linkConductor = "integrations.conductor"
    static let linkPane = "integrations.pane"
    /// Each Conductor or Pane workspace's size under its memory in the list.
    static let workspaceDiskInList = "integrations.workspaceDiskInList"
    static let showBranches = "integrations.branches"
    static let showBranchPrefixes = "integrations.branchPrefixes"
    static let showContainers = "integrations.containers"
    static let vercelPreviews = "integrations.vercelPreviews"
    static let githubPullRequests = "integrations.githubPullRequests"

    // Cloud: move agent sessions to a cloud computer while the lid is shut.
    static let cloudEnabled = "cloud.enabled"
    static let cloudProvider = "cloud.provider"
    static let cloudVercelTeam = "cloud.vercelTeam"
    static let cloudVercelProject = "cloud.vercelProject"
    /// Start as the lid closes past `cloudClosingAngle` on Macs with a lid angle sensor.
    static let cloudLidAngle = "cloud.lidAngle"
    /// The angle, in degrees, the lid has to close past for that.
    static let cloudClosingAngle = "cloud.closingAngle"
    /// Open each session in the terminal again when it comes back.
    static let cloudReopen = "cloud.reopen"
    /// When the token Claude Code refused in the cloud was saved.
    static let cloudRejectedToken = "cloud.rejectedToken"
    /// A chime (and a trackpad tap) as work leaves and comes back.
    static let cloudSound = "cloud.sound"

    enum IconStyle: String, CaseIterable {
        case colon, colonCount, count
        var label: String {
            switch self {
            case .colon: return "Colon"
            case .colonCount: return "Colon + count"
            case .count: return "Count"
            }
        }
    }

    enum CleanUpMode: String, CaseIterable {
        case off, ask, automatic
        var label: String { rawValue == "off" ? "Off" : rawValue == "ask" ? "Ask" : "Automatic" }
    }

    static let defaultProtected = ["postgres", "redis-server", "mongod", "mysqld", "mysql"]

    static func register() {
        UserDefaults.standard.register(defaults: [
            language: InterfaceLanguage.system.rawValue,
            iconStyle: IconStyle.colonCount.rawValue,
            editor: "auto",
            terminal: "com.apple.Terminal",
            hotkey: true,
            scanInterval: 2.0,
            shareUsage: true,
            thresholdGB: 2.0,
            leakWarnings: true,
            snoozeMinutes: 60,
            startStop: false,
            cleanUpMode: CleanUpMode.ask.rawValue,
            cleanUpNotify: true,
            cleanUpDeletedWorktree: true,
            cleanUpIdleHours: 4,
            cleanUpRunningDays: 3,
            protectedProcesses: defaultProtected,
            forceQuitSeconds: 3.0,
            linkClaude: true,
            linkCodex: true,
            linkConductor: true,
            linkPane: true,
            workspaceDiskInList: false,
            tipReminder: true,
            showBranches: true,
            showBranchPrefixes: false,
            showContainers: true,
            // Both make network calls through `gh`, so they're opt-in.
            vercelPreviews: false,
            githubPullRequests: false,
            // Sends code to the person's own cloud account, so it's opt-in.
            cloudEnabled: false,
            cloudProvider: CloudProviderKind.vercel.rawValue,
            cloudLidAngle: true,
            cloudClosingAngle: LidMonitor.defaultClosingAngle,
            cloudReopen: true,
            cloudSound: true,
        ])
    }

    static var defaults: UserDefaults { .standard }
}
