import SwiftUI

struct ActivityMetricPresentation {
    let title: String
    var metricName: String?
    let dataName: String
    let tint: Color
    let text: (Double?) -> String
    var monthlyValue: KeyPath<[Double], Double?> = \.average
    let hourlyChartTitle: String
    let dailyChartTitle: String
    let monthlyChartTitle: String
    let hourlySubtitle: String
    let dailySubtitle: (MetricBarPoint, ActivityMetricData, ScoreTimeframe) -> String
    let hourlyBars: MetricBarStyle
    let dailyBars: MetricBarStyle
    let timelineTitle: String
    let patternColor: (Double?, ActivityMetricData) -> Color
    let legend: MetricLegend
    let consistency: ActivityConsistency
}

struct ActivityConsistency {
    let title: String
    let totalTitle: (ScoreTimeframe) -> String
    let countedDaysTitle: String
    let countsDay: (Double) -> Bool
    var previousTitle: ((ScoreTimeframe) -> String)?
}

struct ActivityMetricData {
    let dailyValues: [Double]
    let dailyPoints: [MetricDisplayPoint]
    let averagePoint: Double?
    let bars: [MetricBarPoint]

    init(
        detail: ActivityMetricDetail,
        timeframe: ScoreTimeframe,
        monthlyValue: KeyPath<[Double], Double?>
    ) {
        dailyValues = detail.chart.points.elapsedByDate().compactMap(\.item.value)
        dailyPoints = MetricDisplayPoint.points(
            from: detail.chart.points,
            timeframe: timeframe,
            monthlyValue: monthlyValue
        )
        averagePoint = dailyPoints.compactMap(\.value).average
        bars = timeframe == .day
            ? MetricBarPoint.hourly(from: detail.intraday.points)
            : MetricBarPoint.daily(from: dailyPoints, timeframe: timeframe)
    }

    func bestText(for timeframe: ScoreTimeframe, text: (Double?) -> String) -> String {
        let best = dailyPoints.max { ($0.value ?? 0) < ($1.value ?? 0) }
        guard let best, let value = best.value else { return "--" }
        let label = timeframe == .month
            ? ScoreDateFormatters.compactDate.string(from: best.date)
            : best.axisLabel(for: timeframe)
        return "\(text(value)) \(label)"
    }
}

struct ActivityMetricScreen<Summary: View>: View {
    let client: DashboardAPIClient
    let resource: DetailResource
    let load: (Date, ScoreTimeframe) async throws -> ActivityMetricDetail
    let presentation: ActivityMetricPresentation
    @ViewBuilder let summary: (ActivityMetricDetail, ActivityMetricData, ScoreTimeframe) -> Summary

    var body: some View {
        MetricDetailScreen(
            title: presentation.title,
            metricName: presentation.metricName ?? presentation.title,
            timeframeAccessibilityLabel: "\(spokenTitle) timeframe",
            timeframes: ScoreTimeframe.allCases,
            initialTimeframe: .day,
            backendBaseURL: client.baseURL,
            cached: { client.cachedDetail(resource, date: $0, timeframe: $1) },
            load: load,
            prepare: { ActivityMetricData(
                detail: $0,
                timeframe: $1,
                monthlyValue: presentation.monthlyValue
            ) }
        ) { detail, data, timeframe in
            VStack(alignment: .leading, spacing: 18) {
                summary(detail, data, timeframe)
                ActivityChartPanel(presentation: presentation, data: data, timeframe: timeframe)
                ActivityPatternPanel(presentation: presentation, data: data, timeframe: timeframe)
                if timeframe != .day {
                    DetailSection(
                        title: presentation.consistency.title,
                        systemImage: "checkmark.seal.fill"
                    ) {
                        MetricSummaryRows(rows: consistencyRows(
                            summary: detail.summary,
                            data: data,
                            timeframe: timeframe
                        ))
                    }
                }
            }
        }
    }

    private var spokenTitle: String {
        presentation.title.lowercased().sentenceCased
    }

    private func consistencyRows(
        summary: BaselineMetricSummary,
        data: ActivityMetricData,
        timeframe: ScoreTimeframe
    ) -> [MetricSummaryItem] {
        let consistency = presentation.consistency
        let countedDays = data.dailyValues.filter(consistency.countsDay).count
        var rows: [MetricSummaryItem] = [
            (consistency.totalTitle(timeframe), presentation.text(data.dailyValues.total)),
            ("Daily average", presentation.text(summary.primaryValue)),
            (consistency.countedDaysTitle, "\(countedDays) / \(data.dailyValues.count)"),
            (
                timeframe == .year ? "Best month" : "Best day",
                data.bestText(for: timeframe, text: presentation.text)
            )
        ]
        if let previousTitle = consistency.previousTitle {
            let change = summary.absoluteChange.map { change in
                "\(change > 0 ? "+" : "")\(presentation.text(change)) avg/day"
            }
            rows.append((previousTitle(timeframe), change ?? "No prior data"))
        }
        if let recorded = summary.recordedText("days") {
            rows.append(("Recorded", recorded))
        }
        return rows
    }
}

private struct ActivityChartPanel: View {
    let presentation: ActivityMetricPresentation
    let data: ActivityMetricData
    let timeframe: ScoreTimeframe
    @State private var selectedID: String?

    private var hasData: Bool {
        timeframe == .day ? data.bars.latestActive != nil : data.bars.latest != nil
    }

    var body: some View {
        let style = timeframe == .day ? presentation.hourlyBars : presentation.dailyBars

        DetailSection(title: title, systemImage: "chart.bar.fill") {
            if hasData {
                MetricBarChart(
                    points: data.bars,
                    timeframe: timeframe,
                    style: style,
                    selectedID: $selectedID
                )
                    .frame(height: timeframe == .year ? 224 : 236)
                if let selected = data.bars.selected(selectedID, default: style.defaultReadout) {
                    ChartReadout(
                        title: selected.readoutLabel,
                        subtitle: timeframe == .day
                            ? presentation.hourlySubtitle
                            : presentation.dailySubtitle(selected, data, timeframe),
                        value: presentation.text(selected.value)
                    )
                    .padding(.top, 2)
                }
            } else {
                Text("No \(presentation.dataName) data was detected for this timeframe.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 160, alignment: .center)
            }
        }
    }

    private var title: String {
        switch timeframe {
        case .day: return presentation.hourlyChartTitle
        case .week, .month: return presentation.dailyChartTitle
        case .year: return presentation.monthlyChartTitle
        }
    }
}

private struct ActivityPatternPanel: View {
    let presentation: ActivityMetricPresentation
    let data: ActivityMetricData
    let timeframe: ScoreTimeframe

    var body: some View {
        DetailSection(title: title, systemImage: "square.grid.3x3.fill") {
            if timeframe != .day {
                MetricPatternDots(
                    dots: zip(data.dailyPoints, data.bars).map(dot),
                    timeframe: timeframe,
                    diameter: timeframe == .month ? 11 : 13
                )
                presentation.legend
            } else if data.bars.latestActive != nil {
                ActivityTimeline(hours: data.bars, tint: presentation.tint, text: presentation.text)
            } else {
                Text("No hourly \(presentation.dataName) data was detected for this day.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var title: String {
        switch timeframe {
        case .day: return presentation.timelineTitle
        case .week: return "Week Pattern"
        case .month: return "Month Pattern"
        case .year: return "Seasonality"
        }
    }

    private func dot(for point: MetricDisplayPoint, bar: MetricBarPoint) -> MetricPatternDot {
        MetricPatternDot(
            id: point.id,
            label: bar.axisLabel,
            color: presentation.patternColor(point.value, data),
            accessibilityLabel: "\(bar.readoutLabel), \(presentation.text(point.value))"
        )
    }
}

private struct ActivityTimeline: View {
    let hours: [MetricBarPoint]
    let tint: Color
    let text: (Double?) -> String

    private let segments = [
        (title: "Morning", systemImage: "sunrise.fill", hours: 0...11),
        (title: "Afternoon", systemImage: "sun.max.fill", hours: 12...16),
        (title: "Evening", systemImage: "sunset.fill", hours: 17...23)
    ]

    var body: some View {
        let dayTotal = max(hours.total, 1)

        VStack(spacing: 10) {
            ForEach(segments, id: \.title) { segment in
                let value = Array(hours[segment.hours]).total
                row(
                    title: segment.title,
                    systemImage: segment.systemImage,
                    value: value,
                    ratio: value / dayTotal
                )
            }
        }
    }

    private func row(
        title: String,
        systemImage: String,
        value: Double,
        ratio: Double
    ) -> some View {
        HStack(spacing: 12) {
            TintedCircleIcon(systemImage: systemImage, tint: tint)

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(text(value))
                        .font(.subheadline.weight(.bold))
                        .monospacedDigit()
                }
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.08))
                        Capsule()
                            .fill(tint.gradient)
                            .frame(width: proxy.size.width * min(max(ratio, 0), 1))
                    }
                }
                .frame(height: 6)
            }
        }
    }
}

struct GoalProgress {
    let total: Double?
    let target: Double

    var ratio: Double {
        guard target > 0 else { return 0 }
        return min(max((total ?? 0) / target, 0), 1.25)
    }

    var isMet: Bool { ratio >= 1 }

    var percentText: String {
        "\(Int((ratio * 100).rounded()))%"
    }
}

struct GoalSummaryPanel: View {
    let eyebrow: String
    let accent: Color
    let goal: GoalProgress
    let isMissing: Bool
    let dailyAverage: Double?
    let timeframe: ScoreTimeframe
    let unit: String
    let caption: String
    let ringUnit: String
    let spokenUnit: String
    let text: (Double?) -> String

    var body: some View {
        let accessibilityLabel = "\(text(goal.total)) \(spokenUnit)"

        MetricHeroPanel(
            eyebrow: eyebrow,
            headline: headline,
            value: wholeNumberText(goal.total),
            unit: unit,
            caption: caption,
            accent: accent,
            stats: [
                timeframe == .day
                    ? MetricHeroStat(title: "Today", value: text(goal.total))
                    : MetricHeroStat(title: "Daily average", value: text(dailyAverage)),
                MetricHeroStat(title: "Goal", value: text(goal.target)),
                MetricHeroStat(title: "Remaining", value: remainingText)
            ],
            ring: MetricHeroRing(
                value: goal.total.map(compactNumberText),
                unit: ringUnit,
                caption: goal.percentText,
                progress: goal.ratio,
                tint: accent,
                accessibilityLabel: accessibilityLabel
            ),
            accessibilityLabel: accessibilityLabel
        )
    }

    private var headline: String {
        if isMissing {
            return "No data"
        }
        return goal.isMet ? "Goal met" : "\(goal.percentText) goal"
    }

    private var remainingText: String {
        let remaining = goal.target - (goal.total ?? 0)
        return remaining <= 0 ? "\(text(abs(remaining))) over" : text(remaining)
    }
}

func wholeNumberText(_ value: Double?) -> String {
    guard let value else { return "--" }
    let whole = Int(value.rounded())
    return wholeNumberFormatter.string(from: NSNumber(value: whole)) ?? "\(whole)"
}

func compactNumberText(_ value: Double) -> String {
    let absolute = abs(value)
    if absolute >= 1_000_000 {
        return String(format: "%.1fM", value / 1_000_000)
    }
    if absolute >= 10_000 {
        return "\(Int((value / 1_000).rounded()))k"
    }
    if absolute >= 1_000 {
        return String(format: "%.1fk", value / 1_000)
    }
    return "\(Int(value.rounded()))"
}

private let wholeNumberFormatter: NumberFormatter = {
    let formatter = NumberFormatter()
    formatter.numberStyle = .decimal
    formatter.maximumFractionDigits = 0
    return formatter
}()
