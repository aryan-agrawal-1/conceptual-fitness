import SwiftUI

struct DistanceDetailView: View {
    @Environment(\.profileUnits) private var units
    let client: DashboardAPIClient

    private let lightColor = Color.mint.opacity(0.42)

    var body: some View {
        ActivityMetricScreen(
            client: client,
            resource: .distance,
            load: client.loadDistanceDetail,
            presentation: presentation
        ) { detail, data, timeframe in
            DistanceSummaryPanel(detail: detail, data: data, timeframe: timeframe)
        }
    }

    private var presentation: ActivityMetricPresentation {
        ActivityMetricPresentation(
            title: "Distance",
            dataName: "distance",
            tint: .mint,
            text: units.distanceText,
            monthlyValue: \.recordedTotal,
            hourlyChartTitle: "Hourly Distance",
            dailyChartTitle: "Daily Distance",
            monthlyChartTitle: "Monthly Distance",
            hourlySubtitle: "Hourly distance",
            dailySubtitle: dailySubtitle,
            hourlyBars: barStyle(defaultReadout: \.latestActive),
            dailyBars: barStyle(defaultReadout: \.latest),
            timelineTitle: "Movement Timeline",
            patternColor: patternColor,
            legend: MetricLegend(
                items: [
                    MetricStatus(title: "Long", color: .green),
                    MetricStatus(title: "Typical", color: .mint),
                    MetricStatus(title: "Light", color: lightColor),
                    .missing
                ],
                spacing: 10
            ),
            consistency: ActivityConsistency(
                title: "Distance & Consistency",
                totalTitle: { $0 == .year ? "Year total" : "Total distance" },
                countedDaysTitle: "Active days",
                countsDay: { $0 > 0 },
                previousTitle: { "Previous \($0.rawValue)" }
            )
        )
    }

    private func barStyle(defaultReadout: [MetricBarPoint].Selection) -> MetricBarStyle {
        MetricBarStyle(
            yAxisWidth: 46,
            barWidth: 4...16,
            color: { value, isMarked in
                guard value > 0 else { return MetricStatus.missing.color }
                return isMarked ? .green : .mint
            },
            highlightsMarkedBar: true,
            groupsAxisWithGrid: true,
            defaultReadout: defaultReadout,
            defaultMarker: \.latest,
            text: units.distanceText,
            tickText: { units.distanceText($0, compact: true) }
        )
    }

    private func dailySubtitle(
        for bar: MetricBarPoint,
        data: ActivityMetricData,
        timeframe: ScoreTimeframe
    ) -> String {
        guard let value = bar.value, let average = data.averagePoint, average > 0 else {
            return "No distance recorded"
        }
        if value == data.bars.highest?.value {
            return timeframe == .year ? "Longest month" : "Longest day"
        }
        if value >= average * 1.15 {
            return "Above average"
        }
        if value <= average * 0.75 {
            return "Below average"
        }
        return "Near average"
    }

    private func patternColor(for value: Double?, data: ActivityMetricData) -> Color {
        guard let value, value > 0 else { return MetricStatus.missing.color }
        guard let average = data.averagePoint, average > 0 else { return .mint }
        if value >= average * 1.15 { return .green }
        if value <= average * 0.75 { return lightColor }
        return .mint
    }
}

private struct DistanceSummaryPanel: View {
    @Environment(\.profileUnits) private var units
    let detail: DistanceDetail
    let data: ActivityMetricData
    let timeframe: ScoreTimeframe

    var body: some View {
        let isDay = timeframe == .day
        let dayTotal = detail.summary.latestValue ?? data.dailyValues.first
        let primaryText = units.distanceText(isDay ? dayTotal : detail.summary.primaryValue)
        let primaryLabel = isDay ? "total distance" : "daily average"

        MetricHeroPanel(
            eyebrow: "Distance",
            headline: headline,
            value: primaryText,
            unit: "",
            caption: primaryLabel,
            accent: HealthTheme.distance,
            stats: [
                MetricHeroStat(
                    title: isDay ? "Today" : "Period total",
                    value: units.distanceText(isDay ? dayTotal : data.dailyValues.total)
                ),
                isDay
                    ? MetricHeroStat(title: "Active hours", value: activeHoursText)
                    : MetricHeroStat(
                        title: timeframe == .year ? "Best month" : "Best day",
                        value: data.bestText(for: timeframe, text: units.distanceText)
                    ),
                MetricHeroStat(title: "Trend", value: metricHeroTrendText(detail.summary.trend))
            ],
            accessibilityLabel: "\(primaryText) \(primaryLabel)"
        )
    }

    private var activeHoursText: String {
        guard detail.intraday.available else { return "--" }
        return "\(data.bars.filter { ($0.value ?? 0) > 0 }.count) / 24"
    }

    private var headline: String {
        if detail.summary.dataQuality == "missing" || data.dailyValues.isEmpty {
            return "No data"
        }
        switch detail.summary.trend {
        case "up": return "Distance up"
        case "down": return "Distance down"
        case "flat": return "Steady"
        default: return "Recorded"
        }
    }
}

#Preview {
    NavigationStack {
        DistanceDetailView(client: DashboardAPIClient())
    }
}
