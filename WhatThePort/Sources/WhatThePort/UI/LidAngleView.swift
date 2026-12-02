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

/// The lid, seen from the side, at its live angle, with the angle the
/// hand-over starts at drawn in and a slider to move it.
struct LidAngleView: View {
    @Binding var threshold: Int
    @StateObject private var live = LiveLidAngle()

    var body: some View {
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
        .padding(.vertical, 4)
        .onAppear { live.start() }
        .onDisappear { live.stop() }
    }
}

/// Side view: the base runs right from the hinge and the lid rises from it,
/// 0° shut and 90° upright. The shaded wedge below the start angle is where
/// closing sets the hand-over off; the lid turns amber inside it.
private struct LidDiagram: View {
    let angle: Int?
    let threshold: Int

    var body: some View {
        Canvas { context, size in
            let hinge = CGPoint(x: 56, y: size.height - 8)
            let length: CGFloat = 72
            func point(_ degrees: Double, _ radius: CGFloat) -> CGPoint {
                let radians = degrees * .pi / 180
                return CGPoint(x: hinge.x + radius * cos(radians), y: hinge.y - radius * sin(radians))
            }

            // Where closing starts the hand-over.
            var wedge = Path()
            wedge.move(to: hinge)
            wedge.addArc(center: hinge, radius: length, startAngle: .degrees(0), endAngle: .degrees(-Double(threshold)), clockwise: true)
            wedge.closeSubpath()
            context.fill(wedge, with: .color(Theme.amber.opacity(0.12)))
            var line = Path()
            line.move(to: hinge)
            line.addLine(to: point(Double(threshold), length))
            context.stroke(line, with: .color(Theme.amber), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

            // The base.
            var base = Path()
            base.move(to: hinge)
            base.addLine(to: CGPoint(x: hinge.x + length, y: hinge.y))
            context.stroke(base, with: .color(Theme.text3), style: StrokeStyle(lineWidth: 3, lineCap: .round))

            // The lid, live.
            if let angle {
                var lid = Path()
                lid.move(to: hinge)
                lid.addLine(to: point(Double(min(angle, 150)), length))
                context.stroke(lid, with: .color(angle < threshold ? Theme.amber : Theme.text1),
                               style: StrokeStyle(lineWidth: 3, lineCap: .round))
            }
        }
        .accessibilityElement()
        .accessibilityLabel(angle.map { L10n.format("Lid now: %d°", $0) } ?? "")
    }
}
