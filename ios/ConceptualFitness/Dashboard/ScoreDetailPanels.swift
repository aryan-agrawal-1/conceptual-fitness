import SwiftUI

typealias ScoreComponentStyle = (color: Color, systemImage: String)

struct ScoreSection<Content: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder let content: Content

    var body: some View {
        DetailSection(title: title, systemImage: systemImage, spacing: 12, cornerRadius: 18) {
            content
        }
    }
}

struct ScoreExplanationPanel: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
            .lineSpacing(3)
            .paddedPanel(16, cornerRadius: 16)
    }
}

struct ScoreDriverPanel: View {
    let title: String
    let items: [ScoreComponentItem]
    let emptyText: String
    let style: (_ key: String) -> ScoreComponentStyle

    var body: some View {
        ScoreSection(title: title, systemImage: "slider.horizontal.3") {
            if items.isEmpty {
                Text(emptyText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ScoreComponentRows(items: items, style: style)
            }
        }
    }
}

struct ScoreComponentRows: View {
    let items: [ScoreComponentItem]
    let style: (_ key: String) -> ScoreComponentStyle
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 12) {
            ForEach(items) { item in
                row(for: item, style: style(item.key))
            }
        }
    }

    private func row(for item: ScoreComponentItem, style: ScoreComponentStyle) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            AdaptiveStack(largeSpacing: 2) {
                Label(item.label, systemImage: style.systemImage)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(style.color.forText)
                Spacer(minLength: typeSize.isAccessibilitySize ? 0 : nil)
                Text(item.score.clean)
                    .font(.subheadline.weight(.bold))
            }

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(HealthTheme.track)
                    Capsule()
                        .fill(style.color.gradient)
                        .frame(width: proxy.size.width * CGFloat(min(max(item.score / 100, 0), 1)))
                }
            }
            .frame(height: 9)

            if let message = item.message {
                Text(message)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }
}

struct ScoreReasonsPanel: View {
    let reasons: [ScoreReason]

    var body: some View {
        ScoreSection(title: "Reasons", systemImage: "exclamationmark.circle.fill") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(reasons.enumerated()), id: \.offset) { _, reason in
                    HStack(alignment: .top, spacing: 10) {
                        Circle()
                            .fill(reason.direction == "negative" ? Color.orange : Color.green)
                            .frame(width: 8, height: 8)
                            .padding(.top, 6)
                        Text((reason.message ?? "").replacingOccurrences(of: "_", with: " "))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

protocol ScoreChartPoint {
    var date: String? { get }
    var monthStartDate: String? { get }
}

extension ScoreChartPoint {
    func label(for timeframe: ScoreTimeframe) -> String {
        if timeframe == .year, let monthStartDate {
            return ScoreDateFormatters.monthLabel(from: monthStartDate)
        }
        return date.map(timeframe == .month ? ScoreDateFormatters.shortDateLabel : ScoreDateFormatters.weekdayLabel) ?? "--"
    }

    func readoutLabel(for timeframe: ScoreTimeframe) -> String {
        if timeframe == .year, let monthStartDate {
            return ScoreDateFormatters.monthReadoutLabel(from: monthStartDate)
        }
        return date.map(ScoreDateFormatters.weeklySelectedDateLabel) ?? "--"
    }
}

func scoreProgress(_ score: Double?) -> Double {
    min(max((score ?? 0) / 100, 0), 1)
}

func scoreBaselineText(_ relation: String?) -> String? {
    switch relation {
    case "above_baseline": return "Above baseline"
    case "below_baseline": return "Below baseline"
    case "at_baseline": return "At baseline"
    default: return nil
    }
}
