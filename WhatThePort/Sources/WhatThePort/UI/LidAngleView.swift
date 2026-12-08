import SwiftUI

/// Reads the lid angle ten times a second while Settings shows it.
@MainActor
final class LiveLidAngle: ObservableObject {
    @Published private(set) var angle: Int?
    private var sensor: LidAngleSensor?
    private var timer: Timer?

    func start() {
        guard timer == nil else { return }
        sensor = LidAngleSensor()
        angle = sensor?.angle()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let reading = self.sensor?.angle(), reading != self.angle else { return }
                self.angle = reading
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        sensor = nil
    }
}

/// A dry run of closing the lid. Real hand-overs are paused while it runs,
/// and the chimes play where they would: as the lid closes past the start
/// angle, and as it opens far enough to bring the work back.
@MainActor
final class LidRehearsal: ObservableObject {
    enum Stage: Equatable { case off, waitingToClose, closed, reopened }

    @Published private(set) var stage: Stage = .off
    private var lastAngle: Int?
    private var ending: Task<Void, Never>?

    func start() {
        stage = .waitingToClose
        lastAngle = nil
        CloudHandoverCenter.shared.rehearsing = true
        // Never leave the real thing paused for long.
        end(after: 120)
    }

    func stop() {
        ending?.cancel()
        ending = nil
        stage = .off
        CloudHandoverCenter.shared.rehearsing = false
    }

    func update(angle: Int?, threshold: Int) {
        guard let angle else { return }
        defer { lastAngle = angle }
        guard let previous = lastAngle else { return }
        switch stage {
        case .waitingToClose where previous >= threshold && angle < threshold:
            stage = .closed
            CloudCue.play(.leaving, always: true)
        case .closed where angle > threshold + LidMonitor.reopenMargin:
            stage = .reopened
            CloudCue.play(.back, always: true)
            end(after: 5)
        default:
            break
        }
    }

    private func end(after seconds: Double) {
        ending?.cancel()
        ending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }
}

/// Settings → Cloud → Try it: the lid seen from the side at its live angle,
/// the angle the hand-over starts at, and a rehearsal that moves nothing.
struct LidTryItView: View {
    @Binding var threshold: Int
    @StateObject private var live = LiveLidAngle()
    @StateObject private var rehearsal = LidRehearsal()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 18) {
                LidDiagram(angle: live.angle, threshold: threshold)
                    .frame(width: 136, height: 86)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(L10n.text("Start at"))
                        Spacer()
                        Text(L10n.format("%d°", threshold)).monospacedDigit().foregroundStyle(Theme.amber)
                    }
                    Slider(value: Binding(get: { Double(threshold) }, set: { threshold = Int($0.rounded()) }),
                           in: Double(LidMonitor.closingAngles.lowerBound)...Double(LidMonitor.closingAngles.upperBound), step: 5)
                        .labelsHidden()
                    Text(live.angle.map { L10n.format("Lid now: %d°", $0) } ?? L10n.text("Checking…"))
                        .font(Theme.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 10) {
                if rehearsal.stage != .off {
                    Text(L10n.text("Rehearsal"))
                        .font(Theme.caption)
                        .foregroundStyle(Theme.amber)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Theme.amber.opacity(0.15)))
                }
                Text(message)
                    .foregroundStyle(rehearsal.stage == .off ? Color.secondary : Theme.text1)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(rehearsal.stage == .off ? L10n.text("Try it") : L10n.text("Stop")) {
                    rehearsal.stage == .off ? rehearsal.start() : rehearsal.stop()
                }
            }
        }
        .padding(.vertical, 4)
        .onAppear { live.start() }
        .onDisappear {
            live.stop()
            rehearsal.stop()
        }
        .onChange(of: live.angle) { _, angle in rehearsal.update(angle: angle, threshold: threshold) }
    }

    private var message: String {
        switch rehearsal.stage {
        case .off: return L10n.text("Close the lid for practice. Nothing moves to the cloud.")
        case .waitingToClose: return L10n.format("Close the lid slowly past %d°.", threshold)
        case .closed: return L10n.format("The hand-over would start here. Now open it past %d°.", threshold + LidMonitor.reopenMargin)
        case .reopened: return L10n.text("The work would come back here.")
        }
    }
}

/// Side view: the base runs right from the hinge and the lid rises from it,
/// 0° shut and 90° upright. The shaded wedge below the start angle is where
/// closing sets the hand-over off, and the lid turns amber inside it. The
/// faint line above is where opening brings the work back.
private struct LidDiagram: View {
    let angle: Int?
    let threshold: Int

    var body: some View {
        Canvas { context, size in
            let hinge = CGPoint(x: 56, y: size.height - 8)
            let length: CGFloat = 72
            func point(_ degrees: Double, _ radius: CGFloat) -> CGPoint {
                let radians = degrees * .pi / 180
                return CGPoint(x: hinge.x + radius * CGFloat(Foundation.cos(radians)), y: hinge.y - radius * CGFloat(Foundation.sin(radians)))
            }
            func ray(_ degrees: Int) -> Path {
                var path = Path()
                path.move(to: hinge)
                path.addLine(to: point(Double(degrees), length))
                return path
            }

            var wedge = Path()
            wedge.move(to: hinge)
            wedge.addArc(center: hinge, radius: length, startAngle: .degrees(0), endAngle: .degrees(-Double(threshold)), clockwise: true)
            wedge.closeSubpath()
            context.fill(wedge, with: .color(Theme.amber.opacity(0.12)))
            context.stroke(ray(threshold), with: .color(Theme.amber), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            context.stroke(ray(threshold + LidMonitor.reopenMargin), with: .color(Theme.text3), style: StrokeStyle(lineWidth: 1, dash: [2, 4]))

            var base = Path()
            base.move(to: hinge)
            base.addLine(to: CGPoint(x: hinge.x + length, y: hinge.y))
            context.stroke(base, with: .color(Theme.text3), style: StrokeStyle(lineWidth: 3, lineCap: .round))

            if let angle {
                context.stroke(ray(min(angle, 150)), with: .color(angle < threshold ? Theme.amber : Theme.text1),
                               style: StrokeStyle(lineWidth: 3, lineCap: .round))
            }
        }
        .accessibilityElement()
        .accessibilityLabel(angle.map { L10n.format("Lid now: %d°", $0) } ?? "")
    }
}
