import SwiftUI

struct VO2MaxDetailView: View {
    let client: DashboardAPIClient
    var usesPreviewData = false

    var body: some View {
        MetricDetailScreen(
            title: "VO2 Max",
            metricName: "VO2 Max",
            timeframeAccessibilityLabel: "VO2 Max timeframe",
            timeframes: [.week, .month, .year],
            initialTimeframe: .year,
            initialSelectedDate: usesPreviewData ? VO2PreviewData.anchorDate : Date(),
            client: client,
            resource: .vo2Max,
            previewDetail: usesPreviewData ? VO2PreviewData.detail : nil,
            prepare: { (detail: BaselineMetricDetail, timeframe) in
                MetricDisplayPoint.points(from: detail.chart.points, timeframe: timeframe)
            }
        ) { detail, displayPoints, timeframe in
            VStack(alignment: .leading, spacing: 18) {
                VO2SummaryPanel(detail: detail, points: displayPoints, timeframe: timeframe)
                VO2ChartPanel(points: displayPoints, timeframe: timeframe)
                VO2EstimateContextPanel(detail: detail, points: displayPoints, timeframe: timeframe)
            }
        }
    }
}

private struct VO2SummaryPanel: View {
    let detail: BaselineMetricDetail
    let points: [MetricDisplayPoint]
    let timeframe: ScoreTimeframe

    private var values: [Double] {
        points.compactMap(\.value)
    }

    var body: some View {
        let latestText = detail.latestEstimate?.clean

        MetricHeroPanel(
            headline: headline,
            value: latestText,
            unit: latestText == nil ? "" : "ml/kg/min",
            caption: "latest \(detail.latestEstimateDateText(in: points) ?? "estimate")",
            accent: HealthTheme.color(for: .activity),
            stats: [
                MetricHeroStat(title: "Change", value: changeText),
                MetricHeroStat(title: "Best", value: values.max()?.clean ?? "--"),
                MetricHeroStat(title: "Recorded", value: recordedText)
            ],
            accessibilityLabel: "Latest VO2 Max \(latestText ?? "no value") milliliters per kilogram per minute"
        )
    }

    private var headline: String {
        guard detail.latestEstimate != nil else { return "No estimate" }
        switch detail.summary.trend ?? detail.trend.direction {
        case "up": return "Improving"
        case "down": return "Declining"
        case "flat": return "Stable"
        default: return "Estimate"
        }
    }

    private var recordedText: String {
        switch timeframe {
        case .day, .week, .month: return "\(values.count) this \(timeframe.rawValue)"
        case .year: return "\(values.count) months"
        }
    }

    private var changeText: String {
        let earlierValue = values.dropLast().last
        let latestChange = earlierValue.map { values[values.count - 1] - $0 }
        guard let change = latestChange ?? detail.summary.absoluteChange else { return "--" }
        if abs(change) < 0.05 {
            return "0"
        }
        return change > 0 ? "+\(change.clean)" : change.clean
    }
}

private struct VO2ChartPanel: View {
    let points: [MetricDisplayPoint]
    let timeframe: ScoreTimeframe

    private let style = MetricLineStyle(
        color: .green,
        connectsGaps: true,
        bounds: { points in
            let values = points.compactMap(\.value)
            guard let minValue = values.min(), let maxValue = values.max() else { return 0...1 }
            let padding = max(maxValue - minValue, 6) * 0.2
            return (minValue - padding)...(maxValue + padding)
        },
        text: \.clean,
        marksEveryPoint: true
    )

    var body: some View {
        MetricLinePanel(
            title: title,
            points: points,
            timeframe: timeframe,
            unit: "ml/kg/min",
            text: style.text,
            status: { point in
                MetricStatus(
                    title: point.sampleCount > 1 ? "\(point.sampleCount) estimates" : "Estimate",
                    color: .secondary
                )
            }
        ) { selectedPoint, selectedID in
            MetricLineChart(
                points: points,
                selectedPoint: selectedPoint,
                timeframe: timeframe,
                style: style,
                markColor: { _ in .green },
                spokenValue: { "VO2 Max \($0.clean)" },
                selectedID: selectedID
            )
        } emptyState: {
            VStack(spacing: 10) {
                Image(systemName: "figure.walk.motion")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.secondary)
                Text("No VO2 Max estimates in this range.")
                    .font(.subheadline.weight(.semibold))
                Text("Record an outdoor walk, run or hike with heart rate.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 180, alignment: .center)
        }
    }

    private var title: String {
        switch timeframe {
        case .day, .week: return "This Week's Estimates"
        case .month: return "Monthly Estimates"
        case .year: return "12-Month Trend"
        }
    }
}

private struct VO2EstimateContextPanel: View {
    let detail: BaselineMetricDetail
    let points: [MetricDisplayPoint]
    let timeframe: ScoreTimeframe

    private var values: [Double] {
        points.compactMap(\.value)
    }

    var body: some View {
        ScoreSection(title: "Estimate context", systemImage: "waveform.path.ecg.rectangle") {
            MetricSummaryRows(rows: [
                ("Latest", latestText),
                ("Best in range", values.max()?.clean),
                ("Estimates", "\(values.count)"),
                ("Coverage", coverageText),
                ("Confidence", detail.summary.dataQuality?.displayTitle)
            ])
        }
    }

    private var latestText: String? {
        guard let value = detail.latestEstimate?.clean else { return nil }
        guard let date = detail.latestEstimateDateText(in: points) else { return value }
        return "\(value) on \(date)"
    }

    private var coverageText: String? {
        guard let valid = detail.coverage.validDays,
              let expected = detail.coverage.expectedDays
        else {
            return nil
        }
        return "\(valid) / \(expected) days"
    }
}

private extension BaselineMetricDetail {
    var latestEstimate: Double? {
        current?.value ?? summary.latestValue
    }

    func latestEstimateDateText(in points: [MetricDisplayPoint]) -> String? {
        current?.date.map(ScoreDateFormatters.shortDateLabel)
            ?? points.latest.map { ScoreDateFormatters.compactDate.string(from: $0.date) }
    }
}

enum VO2PreviewData {
    static let anchorDate = ScoreDateFormatters.apiDate.date(from: "2026-06-22") ?? Date()

    static func detail(for timeframe: ScoreTimeframe) -> BaselineMetricDetail {
        let range: (start: String, end: String)
        let values: [String: Double]
        let previousPeriodValue: Double
        switch timeframe {
        case .day, .week:
            range = (start: "2026-06-22", end: "2026-06-28")
            values = ["2026-06-22": 48.2]
            previousPeriodValue = 48.0
        case .month:
            range = (start: "2026-06-01", end: "2026-06-30")
            values = ["2026-06-05": 47.8, "2026-06-14": 48.0, "2026-06-22": 48.2]
            previousPeriodValue = 47.6
        case .year:
            range = (start: "2026-01-01", end: "2026-12-31")
            values = [
                "2026-01-10": 46.4,
                "2026-02-21": 47.1,
                "2026-03-14": 47.6,
                "2026-04-18": 47.9,
                "2026-05-16": 48.0,
                "2026-06-22": 48.2
            ]
            previousPeriodValue = 45.7
        }

        let points = dateStrings(in: range).map { point(date: $0, value: values[$0]) }
        let estimates = points
            .filter { $0.value != nil }
            .map { MetricPoint(value: $0.value, date: $0.date) }

        return BaselineMetricDetail(
            current: estimates.last,
            trend: MetricTrend(direction: "up"),
            summary: BaselineMetricSummary(
                primaryValue: estimates.compactMap(\.value).average.map { roundValue($0) },
                latestValue: estimates.last?.value,
                baselineLowerBound: nil,
                baselineUpperBound: nil,
                baselineRelation: "unknown",
                confidencePhase: nil,
                trend: "up",
                absoluteChange: estimates.last?.value.map { roundValue($0 - previousPeriodValue) },
                validDays: estimates.count,
                periodDays: points.count,
                dataQuality: "strong"
            ),
            chart: MetricChart(kind: "daily_metric_baseline", points: points),
            distribution: BaselineMetricDistribution(
                withinCount: 0,
                belowCount: 0,
                aboveCount: 0,
                missingCount: points.count - estimates.count
            ),
            coverage: MetricCoverage(expectedDays: points.count, validDays: estimates.count)
        )
    }

    private static func point(date: String, value: Double?) -> BaselineMetricChartPoint {
        BaselineMetricChartPoint(
            date: date,
            value: value,
            baselineValue: nil,
            baselineLowerBound: nil,
            baselineUpperBound: nil,
            comparison: "unknown"
        )
    }

    private static func dateStrings(in range: (start: String, end: String)) -> [String] {
        guard let start = ScoreDateFormatters.date(fromDay: range.start),
              let end = ScoreDateFormatters.date(fromDay: range.end)
        else {
            return []
        }
        let calendar = ScoreDateFormatters.calendar
        let lastOffset = calendar.dateComponents([.day], from: start, to: end).day ?? 0
        return (0...lastOffset)
            .compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
            .map(ScoreDateFormatters.apiDate.string)
    }

    private static func roundValue(_ value: Double) -> Double {
        (value * 10).rounded() / 10
    }
}

#Preview("VO2 Max detail") {
    NavigationStack {
        VO2MaxDetailView(client: DashboardAPIClient(), usesPreviewData: true)
    }
}
