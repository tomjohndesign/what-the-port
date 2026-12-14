import SwiftUI

extension DotGlyph {
    static let cloud = DotGlyph(rows: [".....", "..##.", ".####", "#####", "....."])
}

// MARK: - Popover

/// Below the servers: a row for each project in the cloud, with its way back,
/// and whatever is on its way there, followed by one card for each conversation
/// that came back or couldn't move until you open or dismiss it. Hidden otherwise.
/// What's working on this Mac already has its own rows above, and moves from the Cloud page.
struct CloudRows: View {
    @ObservedObject var center: CloudHandoverCenter = .shared

    private let maxVisibleRows = 3

    var body: some View {
        if !center.handovers.isEmpty || isStarting || showsProblem {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    CloudProblem(center: center, hideShownInNotes: true)
                    if !center.handovers.isEmpty || isStarting {
                        let returnable = center.handovers.filter { $0.state == .inCloud || $0.state == .failed }
                        CloudSectionHeader(title: L10n.text("In the cloud"),
                                           detail: (center.handovers.first?.machine?.provider ?? CloudHandoverCenter.providerKind).name,
                                           action: returnable.count > 1 ? L10n.text("Bring all back") : nil) {
                            center.bringBack(Set(returnable.map(\.id)))
                        }
                        if center.handovers.count > maxVisibleRows {
                            ScrollView { rows }.frame(height: CGFloat(maxVisibleRows) * 52)
                        } else {
                            rows
                        }
                    }
                }
                .padding(6)
                SectionDivider()
            }
        }
        if !center.notes.isEmpty {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    CloudSectionHeader(title: L10n.text("From the cloud"),
                                       detail: center.notes.count > Self.visibleNotes ? String(center.notes.count) : nil,
                                       action: center.notes.count > 1 ? L10n.text("Dismiss all") : nil) {
                        center.dismissNotes()
                    }
                    if center.notes.count > Self.visibleNotes {
                        ScrollView { cards }.frame(height: CGFloat(Self.visibleNotes) * 66)
                    } else {
                        cards
                    }
                }
                .padding(6)
                SectionDivider()
            }
        }
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(center.handovers) { CloudRow(handover: $0, center: center, glyphWidth: Self.portWidth) }
            if isStarting {
                let roots = center.movingRoots ?? center.copyingRoots
                CloudProjectRow(titles: [center.stepText], status: .working,
                                caption: roots.map { ($0 as NSString).lastPathComponent }.sorted().joined(separator: ", "),
                                glyphWidth: Self.portWidth) { EmptyView() }
            }
        }
    }

    private var cards: some View {
        VStack(spacing: 0) {
            ForEach(center.notes) { note in
                CloudNoteCard(note: note, glyphWidth: Self.portWidth, open: { center.open(note) }, dismiss: { center.dismiss(note) })
            }
        }
    }

    /// More scroll, as they'd push the servers off a small screen.
    private static let visibleNotes = 3

    /// The cloud computer is starting or copying projects before Claude stops on the Mac.
    private var isStarting: Bool { center.phase == .leaving && !center.handovers.contains { $0.state == .leaving } }

    private var showsProblem: Bool {
        guard let problem = center.problem else { return false }
        return !center.handovers.contains(where: { $0.state == .failed && $0.error == problem })
            && !center.notes.contains(where: { $0.kind == .couldNotMove && $0.message == problem })
    }

    /// Lines the titles up with the servers' names above.
    private static let portWidth: CGFloat = 48
}

/// Why a move or return didn't work, unless the project's own row or note says so.
private struct CloudProblem: View {
    @ObservedObject var center: CloudHandoverCenter
    var hideShownInNotes = false

    var body: some View {
        if let problem = center.problem,
           !center.handovers.contains(where: { $0.state == .failed && $0.error == problem }),
           (!hideShownInNotes || !center.notes.contains(where: { $0.kind == .couldNotMove && $0.message == problem })) {
            HStack(alignment: .top, spacing: 8) {
                Text(problem).font(Theme.caption).foregroundStyle(Theme.amber).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                IconButton(systemName: "xmark", tint: Theme.text3, background: .clear, size: 16, help: L10n.text("Dismiss")) { center.dismissProblem() }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }
}

extension CloudHandoverCenter {
    /// What a move is doing right now.
    var stepText: String {
        switch step {
        case .copying(let project): return L10n.format("Copying %@…", project)
        case .launching: return L10n.text("Starting Claude…")
        case .starting, nil: return L10n.format("Starting %@…", Self.providerKind.name)
        }
    }
}

/// Every project with Claude working in it: those in the cloud, each with a
/// way back, then those on this Mac, each with a way there.
struct CloudPage: View {
    let back: () -> Void
    @ObservedObject var center: CloudHandoverCenter = .shared
    @ObservedObject var local: MovableProjects = .shared
    /// Measured, so a long list scrolls instead of outgrowing the screen.
    @State private var listHeight: CGFloat = 0

    private let maxListHeight: CGFloat = 420

    var body: some View {
        VStack(spacing: 0) {
            header
            SectionDivider()
            if listHeight > maxListHeight {
                ScrollView { list }.frame(height: maxListHeight)
            } else {
                list
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            PageHeader(title: L10n.text("Cloud"), back: back)
            HStack(alignment: .center) {
                HStack(alignment: .lastTextBaseline, spacing: 6) {
                    Text(String(center.handovers.reduce(0) { $0 + $1.sessions.count }))
                        .font(Theme.display).foregroundStyle(Theme.text1).contentTransition(.numericText())
                    Text(L10n.text("in the cloud")).font(Theme.body).foregroundStyle(Theme.text3)
                }
                Spacer()
                Text((center.handovers.first?.machine?.provider ?? CloudHandoverCenter.providerKind).name)
                    .font(Theme.body).foregroundStyle(Theme.text2)
            }
        }
        .padding(EdgeInsets(top: 12, leading: Theme.inset, bottom: 16, trailing: Theme.inset))
    }

    /// Projects on this Mac, without those whose sessions are already leaving.
    private var here: [MovableProject] {
        local.projects.filter { project in !center.handovers.contains { $0.state == .leaving && $0.snapshot.root == project.root } }
    }

    private func blockedBy(_ project: MovableProject) -> String? {
        CloudHandoverCenter.replacedRoot(in: center.handovers.map(\.snapshot.root), by: project.root)
            .map { ($0 as NSString).lastPathComponent }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            CloudProblem(center: center)
            if !center.handovers.isEmpty {
                let returnable = center.handovers.filter { $0.state == .inCloud || $0.state == .failed }
                CloudSectionHeader(title: L10n.text("In the cloud"),
                                   action: returnable.count > 1 ? L10n.text("Bring all back") : nil) {
                    center.bringBack(Set(returnable.map(\.id)))
                }
                ForEach(center.handovers) { CloudRow(handover: $0, center: center) }
                Text(L10n.text("Bring a session back before you continue it on this Mac."))
                    .font(Theme.caption).foregroundStyle(Theme.text3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
            }
            if !here.isEmpty {
                let movable = here.filter { blockedBy($0) == nil && !center.isMoving($0.root) && !center.isWaitingToMove($0.root) }
                CloudSectionHeader(title: L10n.text("Working on this Mac"),
                                   action: movable.count > 1 ? L10n.text("Move all") : nil) {
                    center.handOver(reason: .manual, roots: Set(movable.map(\.root)))
                }
                ForEach(here) { LocalRow(project: $0, blockedBy: blockedBy($0), center: center) }
            }
            if center.handovers.isEmpty, here.isEmpty {
                Text(L10n.text("No Claude Code session is working right now"))
                    .font(Theme.body).foregroundStyle(Theme.text2)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
            }
        }
        .padding(6)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
    }
}

private struct CloudSectionHeader: View {
    let title: String
    var detail: String?
    let action: String?
    let run: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Text(title).font(Theme.captionMedium).foregroundStyle(Theme.text1)
            if let detail { Text(detail).font(Theme.caption).foregroundStyle(Theme.text3) }
            Spacer(minLength: 8)
            if let action {
                Button(action: run) {
                    Text(action).font(Theme.caption).foregroundStyle(Theme.text2).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28, alignment: .bottom)
        .padding(.bottom, 2)
    }
}

/// One project in the cloud.
private struct CloudRow: View {
    let handover: Handover
    @ObservedObject var center: CloudHandoverCenter
    var glyphWidth: CGFloat = 14

    var body: some View {
        CloudProjectRow(titles: handover.sessions.map { $0.title ?? handover.projectName },
                        status: status, caption: caption, isProblem: isProblem, glyphWidth: glyphWidth) {
            switch handover.state {
            case .leaving, .returning: EmptyView()
            case .inCloud:
                if !center.isWaitingToReturn(handover) {
                    Button(L10n.text("Bring back")) { center.bringBack([handover.id]) }.buttonStyle(PillButtonStyle())
                }
            case .failed where center.isWaitingToReturn(handover): EmptyView()
            case .failed:
                Button(L10n.text("Give up")) { center.discard(handover) }
                    .buttonStyle(PillButtonStyle())
                    .help(L10n.text("Reopen the sessions on the Mac as they were before they left"))
                Button(L10n.text("Try again")) { center.bringBack([handover.id]) }.buttonStyle(PillButtonStyle())
            }
        }
        .help(handover.error ?? "")
    }

    private var stoppedEarly: Bool { handover.hasEnded && handover.sessions.contains { $0.ending == .stopped } }
    private var isProblem: Bool { handover.state == .failed || stoppedEarly }

    private var status: CloudProjectRow<EmptyView>.Status {
        switch handover.state {
        case .leaving, .returning: return .working
        case .failed: return .attention
        case .inCloud: return !handover.hasEnded ? .working : stoppedEarly ? .attention : .done
        }
    }

    private var caption: String {
        if handover.state == .failed, let error = handover.error { return error }
        let text: String
        switch handover.state {
        case .leaving: text = center.stepText
        case .returning: text = L10n.text("Bringing work back…")
        case .inCloud, .failed:
            if center.isWaitingToReturn(handover) {
                text = L10n.text("Waiting…")
            } else if handover.hasEnded {
                text = L10n.text(stoppedEarly ? "Stopped early" : "Finished")
            } else {
                text = L10n.duration(Date().timeIntervalSince(handover.startedAt), short: true)
            }
        }
        return handover.projectName + " · " + text
    }
}

/// One project on this Mac.
private struct LocalRow: View {
    let project: MovableProject
    let blockedBy: String?
    @ObservedObject var center: CloudHandoverCenter

    var body: some View {
        CloudProjectRow(titles: project.sessions.map { $0.title ?? project.name }, status: .working, caption: caption) {
            if blockedBy == nil, !isBusy {
                Button(L10n.text("Move to cloud")) { center.handOver(reason: .manual, roots: [project.root]) }.buttonStyle(PillButtonStyle())
            }
        }
    }

    private var isBusy: Bool { center.isMoving(project.root) || center.isWaitingToMove(project.root) }

    private var caption: String {
        if let blockedBy { return L10n.format("%@ is already in the cloud. Bring it back first.", blockedBy) }
        guard isBusy else { return project.name }
        // Projects copy before Claude stops on the Mac; show which are copying now.
        let detail: String
        if center.copyingRoots.contains(project.root) {
            detail = L10n.format("Copying %@…", project.name)
        } else if center.isMoving(project.root), center.step == .starting {
            detail = center.stepText
        } else {
            detail = L10n.text("Waiting…")
        }
        return project.name + " · " + detail
    }
}

/// A project's sessions, which move together, with its status and buttons.
private struct CloudProjectRow<Buttons: View>: View {
    enum Status { case working, done, attention }

    let titles: [String]
    let status: CloudProjectRow<EmptyView>.Status
    let caption: String
    var isProblem = false
    var glyphWidth: CGFloat = 14
    @ViewBuilder let buttons: Buttons

    private var title: String { titles.joined(separator: ", ") }

    var body: some View {
        HStack(spacing: 10) {
            Group {
                switch status {
                case .working: DotSpinner(size: 14, color: Theme.text2)
                case .done: DotGridView(glyph: .cloud, size: 14, color: Theme.text2)
                case .attention: DotGridView(glyph: .cloud, size: 14, color: Theme.amber)
                }
            }
            .frame(width: glyphWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.bodyMedium)
                    .foregroundStyle(Theme.text1)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(title)
                if !caption.isEmpty {
                    Text(caption)
                        .font(Theme.caption)
                        .foregroundStyle(isProblem ? Theme.amber : Theme.text2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(caption)
                }
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) { buttons }.fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(minHeight: 52)
    }
}

/// What one conversation did in the cloud, and the way back into it.
struct CloudNoteCard: View {
    let note: CloudNote
    var glyphWidth: CGFloat = 48
    let open: () -> Void
    let dismiss: () -> Void
    @State private var isHovered = false

    private var isProblem: Bool { note.kind != .returned }
    private var primaryTitle: String { note.title ?? note.project }

    private var subtitle: String {
        var parts = [note.project]
        switch note.kind {
        case .returned:
            if let summary = note.shortChanges ?? note.changes { parts.append(summary) }
        case .failedInCloud:
            parts.append(L10n.text("Stopped early"))
        case .couldNotMove:
            parts.append(L10n.text("Couldn't move"))
        }
        return parts.joined(separator: " · ")
    }

    private var tooltip: String {
        [note.headline, note.title, note.plainMessage, note.changes, note.reopened ? L10n.text("Open again in your terminal") : nil]
            .compactMap { $0 }
            .joined(separator: "\n")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            DotGridView(glyph: .cloud, size: 14, color: isProblem ? Theme.amber : Theme.text2)
                .padding(.top, 2)
                .frame(width: glyphWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .center, spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(primaryTitle)
                            .font(Theme.bodyMedium)
                            .foregroundStyle(Theme.text1)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(subtitle)
                            .font(Theme.caption)
                            .foregroundStyle(isProblem ? Theme.amber : Theme.text2)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 6)
                    HStack(spacing: 4) {
                        if note.canOpen {
                            Button(note.harness == .conductor ? L10n.text("Open chat") : L10n.text("Open"), action: open)
                                .buttonStyle(PillButtonStyle())
                                .lineLimit(1)
                                .fixedSize()
                                .help(note.harness == .conductor
                                      ? L10n.text("Click to open the chat, then paste to carry on.")
                                      : L10n.text("Open in terminal"))
                        }
                        IconButton(systemName: "xmark", tint: Theme.text3, background: .clear, size: 20, help: L10n.text("Dismiss"), action: dismiss)
                            .accessibilityLabel(L10n.text("Dismiss"))
                    }
                    .fixedSize()
                }
                if let message = note.plainMessage {
                    Text(message)
                        .font(Theme.caption)
                        .foregroundStyle(Theme.text3)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.top, 1)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(minHeight: 52)
        .background(isHovered ? Theme.hover : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .help(tooltip)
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
            }
            .disabled(!enabled)

            Section {
                HStack {
                    Text(candidates.isEmpty ? L10n.text("No Claude Code session is working right now")
                                            : L10n.format("Working now: %d", candidates.count))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(L10n.text(candidates.count > 1 ? "Move all to cloud" : "Move to cloud")) { center.handOver(reason: .manual) }
                        .disabled(candidates.isEmpty || claudeToken != .ready || center.isMovingWork)
                }
            } header: {
                Text(L10n.text("Move it yourself"))
            } footer: {
                Text(L10n.text("The menu bar popover has a button for each project too. Work you move yourself stays in the cloud, even when you open the lid, until you bring it back."))
                    .font(Theme.caption).foregroundStyle(.secondary)
            }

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
                            if handover.state == .inCloud || handover.state == .failed {
                                Button(L10n.text(handover.state == .failed ? "Try again" : "Bring back")) { center.bringBack([handover.id]) }
                                    .disabled(center.isWaitingToReturn(handover))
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
