import SwiftUI

extension DotGlyph {
    static let cloud = DotGlyph(rows: [".....", "..##.", ".####", "#####", "....."])
}

// MARK: - Popover

/// Above the popover's footer while sessions are leaving, working in the
/// cloud or coming back. Hidden otherwise.
struct CloudStrip: View {
    @ObservedObject var center: CloudHandoverCenter = .shared

    var body: some View {
        if center.phase != .idle || !center.handovers.isEmpty {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    if center.phase == .leaving || center.phase == .returning {
                        DotSpinner(size: 14, color: Theme.text2)
                    } else {
                        DotGridView(glyph: .cloud, size: 14, color: center.handovers.contains { $0.state == .failed } ? Theme.amber : Theme.text2)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(Theme.bodyMedium).foregroundStyle(Theme.text1).lineLimit(1)
                        if let detail {
                            Text(detail).font(Theme.caption).foregroundStyle(Theme.text3).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 8)
                    if center.phase == .inCloud {
                        Button(L10n.text("Bring back")) { center.bringBack() }
                            .buttonStyle(PillButtonStyle())
                    }
                }
                .padding(.horizontal, Theme.inset)
                .padding(.vertical, 10)
                SectionDivider()
            }
        }
    }

    private var sessionCount: Int { center.handovers.reduce(0) { $0 + $1.sessions.count } }
    private var providerName: String {
        (center.handovers.first?.machine?.provider ?? CloudHandoverCenter.providerKind).name
    }

    private var title: String {
        switch center.phase {
        case .leaving:
            switch center.step {
            case .starting: return L10n.format("Starting %@…", providerName)
            case .copying(let project): return L10n.format("Copying %@…", project)
            case .launching: return L10n.text("Starting Claude…")
            case nil: return L10n.format("Moving Claude Code to %@…", providerName)
            }
        case .returning: return L10n.text("Bringing work back…")
        case .idle, .inCloud:
            if center.handovers.contains(where: { $0.state == .failed }) { return L10n.text("Some work couldn't come back") }
            return L10n.format("Claude is working in %@", providerName)
        }
    }

    private var detail: String? {
        if let failed = center.handovers.first(where: { $0.state == .failed }) { return failed.error }
        let projects = center.handovers.map(\.projectName).joined(separator: ", ")
        guard !projects.isEmpty else { return nil }
        return L10n.format("Sessions: %d", sessionCount) + " · " + projects
    }
}

// MARK: - Settings

struct CloudPane: View {
    @AppStorage(Preferences.cloudEnabled) private var enabled = false
    @AppStorage(Preferences.cloudProvider) private var provider = CloudProviderKind.vercel.rawValue
    @AppStorage(Preferences.cloudVercelTeam) private var vercelTeam = ""
    @AppStorage(Preferences.cloudVercelProject) private var vercelProject = ""
    @AppStorage(Preferences.cloudLidAngle) private var lidAngle = true
    @AppStorage(Preferences.cloudClosingAngle) private var closingAngle = LidMonitor.defaultClosingAngle
    @AppStorage(Preferences.cloudReopen) private var reopen = true
    @AppStorage(Preferences.cloudSound) private var sound = true
    @ObservedObject private var center = CloudHandoverCenter.shared

    @State private var boatKey = ""
    @State private var vercelToken = ""
    @State private var claudeToken = ""
    @State private var test: TestState = .idle
    @State private var candidates: [LiveClaudeSession] = []
    @State private var vercelCLI: VercelCLIState = .checking
    @State private var hasClaudeToken = false
    @State private var hasProviderKey = false
    @State private var copiedPrompt = false

    init() {}

    /// Snapshot mode: shows `provider` without touching the app's settings.
    init(previewing provider: CloudProviderKind, store: UserDefaults) {
        store.set(provider.rawValue, forKey: Preferences.cloudProvider)
        _provider = AppStorage(wrappedValue: CloudProviderKind.vercel.rawValue, Preferences.cloudProvider, store: store)
    }

    enum VercelCLIState: Equatable { case checking, signedIn(String), signedOut, notInstalled }

    /// The Vercel CLI handles the sign-in, team and project, so nothing needs pasting.
    private var usesVercelCLI: Bool { if case .signedIn = vercelCLI { return true }; return vercelCLI == .signedOut }

    enum TestState: Equatable { case idle, testing, passed, failed(String) }

    private var kind: CloudProviderKind { CloudProviderKind(rawValue: provider) ?? .vercel }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $enabled) {
                    SettingLabel(L10n.text("Move Claude Code to the cloud when the lid closes"),
                                 caption: L10n.text("Claude keeps working on a cloud computer in your own account while the Mac sleeps. Open the lid and the work comes back."))
                }
            }

            // Without every step, closing the lid does nothing, so each one shows where it stands.
            Section {
                ForEach(setupSteps) { step in
                    HStack(spacing: 12) {
                        SetupStatus(state: step.state)
                        SettingLabel(step.title, caption: step.detail)
                        Spacer(minLength: 0)
                    }
                }
                HStack(spacing: 10) {
                    Text(setupSummary)
                        .foregroundStyle(setupSteps.contains { $0.state == .needed } ? Theme.amber : Color.secondary)
                    Spacer()
                    Button(copiedPrompt ? L10n.text("Copied") : L10n.text("Copy setup prompt"), action: copySetupPrompt)
                }
            } header: {
                Text(L10n.text("Setup"))
            } footer: {
                Text(L10n.text("Paste the prompt into Claude Code. It checks each step, installs and signs in to what it can, and walks you through the rest. Tokens stay out of the chat."))
                    .font(Theme.caption).foregroundStyle(.secondary)
            }

            Section {
                Picker(L10n.text("Cloud computer"), selection: $provider) {
                    ForEach(CloudProviderKind.allCases) { Text($0.name).tag($0.rawValue) }
                }
                switch kind {
                case .boat:
                    SecureField(L10n.text("API key"), text: $boatKey, prompt: Text("boat_…"))
                        .onChange(of: boatKey) { _, value in CloudKeychain.save(value, for: .boat); test = .idle; refreshKeys() }
                case .vercel:
                    // The Setup list above shows the CLI; without it, a token, project and team stand in.
                    if vercelCLI == .notInstalled {
                        SecureField(L10n.text("Access token"), text: $vercelToken)
                            .onChange(of: vercelToken) { _, value in CloudKeychain.save(value, for: .vercel); test = .idle; refreshKeys() }
                        TextField(L10n.text("Project"), text: $vercelProject, prompt: Text(L10n.text("Name or ID")))
                        TextField(L10n.text("Team"), text: $vercelTeam, prompt: Text(L10n.text("Optional")))
                    }
                }
                HStack(spacing: 10) {
                    Button(L10n.text("Test connection"), action: runTest)
                        .disabled(test == .testing)
                    switch test {
                    case .idle: EmptyView()
                    case .testing: DotSpinner(size: 12, color: Theme.text2)
                    case .passed: Text(L10n.text("Connected")).foregroundStyle(.secondary)
                    case .failed(let message): Text(message).foregroundStyle(Theme.red).lineLimit(2)
                    }
                    Spacer()
                    if !(kind == .vercel && usesVercelCLI) {
                        Link(destination: kind.keyURL) {
                            HStack(spacing: 4) {
                                Text(L10n.text(kind == .boat ? "Get an API key" : "Get a token"))
                                Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .semibold))
                            }
                        }
                        .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text(L10n.text("Provider"))
            } footer: {
                Text(kind == .boat
                     ? L10n.text("boat bills machine time only while the lid is shut. A stopped machine keeps its files and costs nothing.")
                     : L10n.text("Billed for active CPU in your Vercel project. Hobby plans stop a sandbox after 45 minutes; Pro allows 24 hours."))
                    .font(Theme.caption).foregroundStyle(.secondary)
            }

            Section {
                SecureField(L10n.text("Token"), text: $claudeToken, prompt: Text("sk-ant-oat…"))
                    .onChange(of: claudeToken) { _, value in CloudKeychain.save(value, for: .claude); refreshKeys() }
            } header: {
                Text("Claude Code")
            } footer: {
                Text(L10n.text("Run claude setup-token in a terminal and paste the token here. It uses your Claude subscription, stays in the Keychain, goes to the cloud only during a hand-over and is deleted there when the work comes back."))
                    .font(Theme.caption).foregroundStyle(.secondary)
            }

            Section(L10n.text("When the lid closes")) {
                Toggle(isOn: $lidAngle) {
                    SettingLabel(L10n.text("Start as the lid closes"),
                                 caption: LidAngleSensor.isPresent
                                    ? L10n.text("Gives the hand-over a head start before the Mac sleeps")
                                    : L10n.text("This Mac has no lid angle sensor, so the hand-over starts as it goes to sleep"))
                }
                .disabled(!LidAngleSensor.isPresent)
                if lidAngle && LidAngleSensor.isPresent {
                    LidAngleView(threshold: $closingAngle)
                }
                Toggle(isOn: $sound) {
                    SettingLabel(L10n.text("Play a sound"),
                                 caption: L10n.text("A chime as Claude leaves for the cloud and when its work comes back. A trackpad you're touching taps too."))
                }
                .onChange(of: sound) { _, on in if on { CloudCue.play(.leaving) } }
                Toggle(isOn: $reopen) {
                    SettingLabel(L10n.text("Reopen sessions in the terminal when they come back"),
                                 caption: L10n.text("Conductor sessions continue when you send the chat a message"))
                }
                HStack {
                    Text(candidates.isEmpty ? L10n.text("No Claude Code session is working right now")
                                            : L10n.format("Working now: %d", candidates.count))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if center.phase == .inCloud {
                        Button(L10n.text("Bring back now")) { center.bringBack() }
                    } else {
                        Button(L10n.text("Hand over now")) { center.handOver(reason: .manual) }
                            .disabled(!enabled || candidates.isEmpty || center.phase != .idle)
                    }
                }
            }
            .disabled(!enabled && center.handovers.isEmpty)

            if !center.handovers.isEmpty || center.problem != nil {
                Section(L10n.text("In the cloud")) {
                    ForEach(center.handovers) { handover in
                        HStack {
                            SettingLabel(handover.projectName, caption: handover.error ?? handover.sessions.compactMap(\.title).joined(separator: ", "))
                            Spacer()
                            if handover.state == .failed {
                                Button(L10n.text("Give up")) { center.discard(handover) }
                                    .help(L10n.text("Reopen the sessions on the Mac as they were before they left"))
                            }
                        }
                    }
                    if let problem = center.problem {
                        Text(problem).font(Theme.caption).foregroundStyle(Theme.red)
                    }
                }
            }

            Section {
                Text(L10n.text("Claude Code sessions working in a terminal or in Conductor move. Conductor's chat won't show what Claude did in the cloud, but Claude remembers it. Ignored files such as .env never leave the Mac. Claude can run commands in the cloud. Its changes come back as uncommitted changes, or on a wtp/cloud branch if you edited the project meanwhile."))
                    .font(Theme.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear {
            boatKey = CloudKeychain.read(.boat) ?? ""
            vercelToken = CloudKeychain.read(.vercel) ?? ""
            claudeToken = CloudKeychain.read(.claude) ?? ""
            candidates = CloudHandoverCenter.candidates()
            refreshKeys()
        }
        .onChange(of: enabled) { _, _ in center.applySettings() }
        .onChange(of: lidAngle) { _, _ in center.applySettings() }
        .onChange(of: closingAngle) { _, _ in center.applySettings() }
        .onChange(of: provider) { _, _ in test = .idle; refreshKeys() }
        .task { await checkVercelCLI() }
        .task {
            // Keep "Working now" current while the pane is open.
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                candidates = CloudHandoverCenter.candidates()
                refreshKeys()
                // Notice `vercel login` or an install done while the pane is open.
                tick += 1
                if kind == .vercel, tick % 5 == 0, vercelCLI != .checking, !isSignedIn { await checkVercelCLI() }
            }
        }
    }

    private var isSignedIn: Bool { if case .signedIn = vercelCLI { return true }; return false }

    private var setupSteps: [CloudSetupStep] {
        let cli: CloudSetup.VercelCLI
        switch vercelCLI {
        case .checking: cli = .checking
        case .signedIn(let user): cli = .signedIn(user)
        case .signedOut: cli = .signedOut
        case .notInstalled: cli = .notInstalled
        }
        return CloudSetup.steps(provider: kind, vercelCLI: cli, hasProviderKey: hasProviderKey, hasClaudeToken: hasClaudeToken,
                                closingAngle: lidAngle && LidAngleSensor.isPresent ? closingAngle : nil,
                                hasExternalDisplay: LidMonitor.hasExternalDisplay)
    }

    private var setupSummary: String {
        let left = setupSteps.filter { $0.state == .needed }.count
        if left > 0 { return L10n.format("Steps left: %d", left) }
        if setupSteps.contains(where: { $0.state == .checking }) { return L10n.text("Checking…") }
        return enabled ? L10n.text("Ready. Close the lid while Claude Code is working.") : L10n.text("Ready. Turn it on above.")
    }

    private func refreshKeys() {
        hasClaudeToken = CloudKeychain.has(.claude)
        hasProviderKey = CloudKeychain.has(kind == .boat ? .boat : .vercel)
    }

    private func copySetupPrompt() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(CloudSetup.agentPrompt(provider: kind), forType: .string)
        copiedPrompt = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            copiedPrompt = false
        }
    }

    private func checkVercelCLI() async {
        guard let cli = await Task.detached(operation: { VercelCLI.find() }).value else {
            vercelCLI = .notInstalled
            return
        }
        vercelCLI = (try? await cli.signedInUser()).flatMap { $0 }.map(VercelCLIState.signedIn) ?? .signedOut
    }

    private func runTest() {
        test = .testing
        let kind = self.kind
        Task {
            do {
                try await kind.provider(credentials: .load()).verify()
                test = .passed
            } catch {
                test = .failed(error.localizedDescription)
            }
        }
    }
}

/// A setup step's state as the app's colon of dots: two white dots when it's
/// ready, amber when it needs you, outlined for a note, a spinner while checking.
private struct SetupStatus: View {
    let state: CloudSetupStep.State

    var body: some View {
        Group {
            switch state {
            case .ready: ColonStatus(status: .running, color: Theme.text1, dot: 5, gap: 4)
            case .needed: ColonStatus(status: .attention, color: Theme.amber, dot: 5, gap: 4)
            case .note: ColonStatus(status: .idle, color: Theme.text3, dot: 5, gap: 4)
            case .checking: DotSpinner(size: 12, color: Theme.text2)
            }
        }
        .frame(width: 14)
    }
}
