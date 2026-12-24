import SwiftUI

struct MetricPatternDot: Identifiable {
    let id: String
    let label: String
    let color: Color
    let accessibilityLabel: String
}

struct MetricPatternDots: View {
    let dots: [MetricPatternDot]
    let timeframe: ScoreTimeframe
    var diameter: CGFloat = 13

    var body: some View {
        switch timeframe {
        case .day:
            HStack(spacing: 9) {
                ForEach(dots, content: dotView)
            }
        case .week, .year:
            HStack(spacing: timeframe == .week ? 9 : 8) {
                ForEach(dots) { dot in
                    dotView(dot)
                        .frame(maxWidth: .infinity)
                }
            }
        case .month:
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 7),
                spacing: 10
            ) {
                ForEach(dots, content: dotView)
            }
        }
    }

    private func dotView(_ dot: MetricPatternDot) -> some View {
        VStack(spacing: 7) {
            Circle()
                .fill(dot.color)
                .frame(width: diameter, height: diameter)
            Text(dot.label)
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .accessibilityLabel(dot.accessibilityLabel)
    }
}

struct MetricLegend: View {
    let items: [MetricStatus]
    var spacing: CGFloat = 12

    var body: some View {
        HStack(spacing: spacing) {
            ForEach(items) { item in
                HStack(spacing: 5) {
                    Circle()
                        .fill(item.color)
                        .frame(width: 8, height: 8)
                    Text(item.title)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
