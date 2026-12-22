import SwiftUI

struct CircularProgressMetric<Center: View>: View {
    let progress: Double
    let tint: Color
    var lineWidth: CGFloat = 11
    let accessibilityLabel: String
    @ViewBuilder let center: Center

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = 0.0
    @State private var hasOverlapped = false

    var body: some View {
        ZStack {
            ProgressRing(
                progress: shown,
                tint: tint,
                lineWidth: lineWidth,
                showsOverlap: progress > 1 || hasOverlapped
            )
            center
        }
        .accessibilityLabel(accessibilityLabel)
        .onAppear { sweep(to: progress) }
        .onChange(of: progress) { _, value in sweep(to: value) }
    }

    private func sweep(to value: Double) {
        guard shown != value else { return }
        if value > 1 { hasOverlapped = true }
        if reduceMotion {
            shown = value
        } else {
            withAnimation(.smooth(duration: 0.6)) { shown = value }
        }
    }
}

private struct ProgressRing: View {
    let progress: Double
    let tint: Color
    let lineWidth: CGFloat
    let showsOverlap: Bool

    private var stroke: StrokeStyle { StrokeStyle(lineWidth: lineWidth, lineCap: .round) }

    var body: some View {
        ZStack {
            Circle()
                .stroke(tint.opacity(0.16), lineWidth: lineWidth)
            RingFirstLap(progress: progress)
                .stroke(tint, style: stroke)
                .rotationEffect(.degrees(-90))
            if showsOverlap {
                RingLeadingShadow(progress: progress, lineWidth: lineWidth)
                    .fill(.black.opacity(0.32))
                    .blur(radius: lineWidth * 0.3)
                    .mask(Circle().stroke(lineWidth: lineWidth))
                    .transition(.identity)
                RingSecondLap(progress: progress)
                    .stroke(tint, style: stroke)
                    .rotationEffect(.degrees(-90))
                    .transition(.identity)
            }
        }
    }
}

private struct RingFirstLap: Shape {
    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        Circle().trim(from: 0, to: min(max(progress, 0), 1)).path(in: rect)
    }
}

private struct RingSecondLap: Shape {
    var progress: Double

    static func length(for progress: Double) -> Double {
        min(max(progress - 1, 0), 0.97)
    }

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        guard progress > 1 else { return Path() }
        return Circle().trim(from: 0, to: Self.length(for: progress)).path(in: rect)
    }
}

private struct RingLeadingShadow: Shape {
    var progress: Double
    let lineWidth: CGFloat

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        guard progress > 1 else { return Path() }
        let radius = min(rect.width, rect.height) / 2
        let lead = Double(lineWidth * 0.35 / max(radius, 1))
        let angle = RingSecondLap.length(for: progress) * 2 * .pi + lead
        let center = CGPoint(x: rect.midX + radius * sin(angle), y: rect.midY - radius * cos(angle))
        return Path(ellipseIn: CGRect(
            x: center.x - lineWidth / 2,
            y: center.y - lineWidth / 2,
            width: lineWidth,
            height: lineWidth
        ))
    }
}
