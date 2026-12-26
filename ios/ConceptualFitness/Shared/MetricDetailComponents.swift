import SwiftUI

struct DetailErrorPanel: View {
    let title: String
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("Retry", action: retry)
                .buttonStyle(.borderedProminent)
                .tint(HealthTheme.whiteTextFill)
                .padding(.top, 4)
        }
        .paddedPanel(cornerRadius: 18)
    }
}

struct DetailSection<Content: View>: View {
    let title: String
    let systemImage: String?
    var spacing: CGFloat = 14
    var cornerRadius: CGFloat = 20
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            if let systemImage {
                Label(title, systemImage: systemImage)
                    .font(.headline)
            } else {
                Text(title)
                    .font(.headline)
            }
            content
        }
        .paddedPanel(cornerRadius: cornerRadius)
    }
}

struct MetricSummaryRow: View {
    let title: String
    let value: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let isLarge = typeSize.isAccessibilitySize
        AdaptiveStack(largeSpacing: 2) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(isLarge ? 2 : 1)
                .minimumScaleFactor(0.78)
                .layoutPriority(1)
            Spacer(minLength: isLarge ? 0 : nil)
            Text(value ?? "--")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(isLarge ? .leading : .trailing)
                .lineLimit(isLarge ? 2 : 1)
                .minimumScaleFactor(0.72)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

typealias MetricSummaryItem = (title: String, value: String?)

struct MetricSummaryRows: View {
    let rows: [MetricSummaryItem]
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: typeSize.isAccessibilitySize ? 18 : 10) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                MetricSummaryRow(title: row.title, value: row.value)
            }
        }
    }
}

struct MetricExplanationPanel: View {
    let title: String
    let systemImage: String
    let paragraphs: [String]

    var body: some View {
        DetailSection(title: title, systemImage: systemImage, spacing: 10) {
            ForEach(paragraphs, id: \.self) { paragraph in
                Text(paragraph)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct StatusPill: View {
    let title: String
    let color: Color

    var body: some View {
        Text(title)
            .font(.caption.weight(.bold))
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color.forText)
    }
}

struct ChartReadout: View {
    let title: String
    let subtitle: String
    var subtitleTint: Color = .secondary
    var subtitleWeight: Font.Weight = .bold
    let value: String
    var unit: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let isLarge = typeSize.isAccessibilitySize
        AdaptiveStack(alignment: .firstTextBaseline, largeSpacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.bold))
                Text(subtitle)
                    .font(.caption.weight(subtitleWeight))
                    .foregroundStyle(subtitleTint)
            }
            Spacer(minLength: isLarge ? 0 : nil)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(.title3.weight(.bold))
                    .monospacedDigit()
                    .lineLimit(unit == nil ? 1 : nil)
                    .minimumScaleFactor(unit == nil ? 0.72 : 1)
                if let unit {
                    Text(unit)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}

struct ChartMarkKey: Equatable {
    let id: String
    let isSelected: Bool
    let value: Double?
    let band: String?
    let markCount: Int
    let geometry: CGRect
}

struct ChartMark<Content: View>: View, Equatable {
    let key: ChartMarkKey
    @ViewBuilder let content: () -> Content

    nonisolated static func == (left: Self, right: Self) -> Bool {
        left.key == right.key
    }

    var body: some View {
        content()
    }
}

extension ClosedRange where Bound == Double {
    func roundedOutward(to step: Double) -> ClosedRange<Double> {
        let lower = (lowerBound / step).rounded(.down) * step
        var upper = (upperBound / step).rounded(.up) * step
        if Int(((upper - lower) / step).rounded()) % 2 != 0 {
            upper += step
        }
        return lower...upper
    }
}

struct TintedCircleIcon: View {
    let systemImage: String
    let tint: Color

    var body: some View {
        Image(systemName: systemImage)
            .font(.subheadline.weight(.bold))
            .foregroundStyle(tint)
            .frame(width: 28, height: 28)
            .background(tint.opacity(0.13), in: Circle())
            .chartTextSize()
    }
}
