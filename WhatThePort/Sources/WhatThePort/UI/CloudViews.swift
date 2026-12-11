import SwiftUI

extension DotGlyph {
    static let cloud = DotGlyph(rows: [".....", "..##.", ".####", "#####", "....."])
}

// MARK: - Popover

/// Above the popover's footer while sessions are leaving, working in the
/// cloud or coming back, then one card for each that came back or couldn't
/// move until you open or dismiss it. Hidden otherwise.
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
        if center.notes.count > Self.visibleNotes {
            HStack {
                Text(L10n.format("From the cloud: %d", center.notes.count))
                    .font(Theme.bodyMedium).foregroundStyle(Theme.text1)
                Spacer(minLength: 8)
                Button(L10n.text("Dismiss all")) { center.dismissNotes() }
                    .buttonStyle(PillButtonStyle())
            }
            .padding(.horizontal, Theme.inset)
            .padding(.vertical, 8)
            SectionDivider()
            ScrollView { cards }.frame(height: 320)
            SectionDivider()
        } else {
            cards
        }
    }

    private var cards: some View {
        VStack(spacing: 0) {
            ForEach(center.notes) { note in
                CloudNoteCard(note: note, open: { center.open(note) }, dismiss: { center.dismiss(note) })
                SectionDivider()
            }
        }
    }

    /// More scroll, as they'd push the servers off a small screen.
    private static let visibleNotes = 3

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

/// What one conversation did in the cloud, and the way back into it.
struct CloudNoteCard: View {
    let note: CloudNote
    let open: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            DotGridView(glyph: .cloud, size: 14, color: note.kind == .returned ? Theme.text2 : Theme.amber)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(note.headline).font(Theme.bodyMedium).foregroundStyle(Theme.text1).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if let title = note.title {
                    Text(title).font(Theme.caption).foregroundStyle(Theme.text3).lineLimit(1)
                }
                if let message = note.plainMessage {
                    Text(message).font(Theme.caption).foregroundStyle(Theme.text2).lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(message)
                }
                if let changes = note.changes {
                    Text(changes).font(Theme.caption).foregroundStyle(Theme.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if note.canOpen {
                    // Side by side where the language leaves room.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { openButton; pasteHint }
                        VStack(alignment: .leading, spacing: 6) { openButton; pasteHint }
                    }
                    .padding(.top, 4)
                } else {
                    Text(L10n.text("Open again in your terminal")).font(Theme.caption).foregroundStyle(Theme.text3)
                }
            }
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.text3)
                    .frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.text("Dismiss"))
            .accessibilityLabel(L10n.text("Dismiss"))
        }
        .padding(.horizontal, Theme.inset)
        .padding(.vertical, 10)
    }

    private var openButton: some View {
        Button(note.harness == .conductor ? L10n.text("Copy message and open chat") : L10n.text("Open in terminal"), action: open)
            .buttonStyle(PillButtonStyle())
            .lineLimit(1)
            .fixedSize()
    }

    @ViewBuilder private var pasteHint: some View {
        if note.harness == .conductor {
            Text(L10n.text("Paste it to carry on")).font(Theme.caption).foregroundStyle(Theme.text3).lineLimit(1).fixedSize()
        }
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
    @State private var test: TestState = .idle
    @State private var candidates: [LiveClaudeSession] = []
    @State private var vercelCLI: VercelCLIState = .checking
    @State private var claudeToken: ClaudeToken.State = .missing
    @State private var hasProviderKey = false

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
                        Spacer(minLength: 8)
                        if let action = step.action {
                            Button(action.label) { CloudSetup.run(action) }
                                .help(L10n.text("Opens your terminal to do this step"))
                        }
                    }
                }
                Text(setupSummary)
                    .foregroundStyle(setupSteps.contains { $0.state == .needed } ? Theme.amber : Color.secondary)
            } header: {
                Text(L10n.text("Setup"))
            } footer: {
                Text(L10n.text("Each button opens your terminal and does the step. You only approve the sign-in in your browser."))
                    .font(Theme.caption).foregroundStyle(.secondary)
            }

            if LidAngleSensor.isPresent {
                Section {
                    LidTryItView(threshold: $closingAngle)
                } header: {
                    Text(L10n.text("Try it"))
                } footer: {
                    Text(L10n.text("A rehearsal plays the chimes where the hand-over would start and where the work would come back. While it runs, closing the lid moves nothing."))
                        .font(Theme.caption).foregroundStyle(.secondary)
                }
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
                // `claude setup-token` makes it; Get token runs that and saves the result, so nothing is pasted.
                LabeledContent(L10n.text("Token")) {
                    HStack(spacing: 8) {
                        Text(tokenStatus).foregroundStyle(claudeToken == .damaged || claudeToken == .rejected ? Theme.amber : Color.secondary)
                        Button(claudeToken == .missing ? L10n.text("Get token") : L10n.text("Replace")) { CloudSetup.run(.getClaudeToken) }
                        if claudeToken != .missing {
                            Button(L10n.text("Remove")) {
                                CloudKeychain.save("", for: .claude)
                                refreshKeys()
                            }
                        }
                    }
                }
            } header: {
                Text("Claude Code")
            } footer: {
                Text(L10n.text("Get token runs claude setup-token in your terminal and saves the token it makes. It uses your Claude subscription, stays in the Keychain, goes to the cloud only during a hand-over and is deleted there when the work comes back."))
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
        return CloudSetup.steps(provider: kind, vercelCLI: cli, hasProviderKey: hasProviderKey, claudeToken: claudeToken,
                                closingAngle: lidAngle && LidAngleSensor.isPresent ? closingAngle : nil,
                                hasExternalDisplay: LidMonitor.hasExternalDisplay)
    }

    private var tokenStatus: String {
        switch claudeToken {
        case .missing: return L10n.text("None yet")
        case .damaged: return L10n.text("Incomplete")
        case .rejected: return L10n.text("Not accepted")
        case .ready: return L10n.text("Saved in the Keychain")
        }
    }

    private var setupSummary: String {
        let left = setupSteps.filter { $0.state == .needed }.count
        if left > 0 { return L10n.format("Steps left: %d", left) }
        if setupSteps.contains(where: { $0.state == .checking }) { return L10n.text("Checking…") }
        return enabled ? L10n.text("Ready. Close the lid while Claude Code is working.") : L10n.text("Ready. Turn it on above.")
    }

    private func refreshKeys() {
        claudeToken = ClaudeToken.state
        hasProviderKey = CloudKeychain.has(kind == .boat ? .boat : .vercel)
    }

    private func checkVercelCLI() async {
        guard let cli = await Task.detached(operation: { VercelCLI.find(fresh: true) }).value else {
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

/// A setup step's state: the dot checkmark from onboarding when it's ready,
/// amber dots when it needs you, outlined dots for a note, a spinner while checking.
private struct SetupStatus: View {
    let state: CloudSetupStep.State

    var body: some View {
        Group {
            switch state {
            case .ready: OnboardingStatusMark(state: .success(""))
            case .needed: ColonStatus(status: .attention, color: Theme.amber, dot: 5, gap: 4)
            case .note: ColonStatus(status: .idle, color: Theme.text3, dot: 5, gap: 4)
            case .checking: DotSpinner(size: 14, color: Theme.text2)
            }
        }
        .frame(width: 20)
    }
}
