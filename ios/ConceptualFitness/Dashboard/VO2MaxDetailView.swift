import SwiftUI

struct VO2MaxDetailView: View {
    let client: DashboardAPIClient

    private let initialSelectedDate: Date
    private let usesPreviewData: Bool

    init(client: DashboardAPIClient, previewDetail: VO2MaxMetricDetail? = nil) {
        self.client = client
        self.usesPreviewData = previewDetail != nil
        self.initialSelectedDate = previewDetail == nil ? Date() : VO2PreviewData.anchorDate
    }

    var body: some View {
        MetricDetailScreen(
            title: "VO2 Max",
            metricName: "VO2 Max",
            timeframeAccessibilityLabel: "VO2 Max timeframe",
            timeframes: [.week, .month, .year],
            initialTimeframe: .year,
            initialSelectedDate: initialSelectedDate,
            backendBaseURL: client.baseURL,
            cached: { date, timeframe in
                if usesPreviewData {
                    return VO2PreviewData.detail(for: timeframe)
                }
                return client.cachedDetail(.vo2Max, date: date, timeframe: timeframe)
            },
            load: { date, timeframe in
                if usesPreviewData {
                    return VO2PreviewData.detail(for: timeframe)
                }
                return try await client.loadVO2MaxDetail(date: date, timeframe: timeframe)
            },
            prepare: { detail, timeframe in
                MetricDisplayPoint.points(from: detail.chart.points, timeframe: timeframe)
            }
        ) { detail, displayPoints, timeframe in
            VStack(alignment: .leading, spacing: 18) {
                VO2SummaryPanel(detail: detail, points: displayPoints, timeframe: timeframe)
                VO2ChartPanel(points: displayPoints, timeframe: timeframe)
                MetricExplanationPanel(
                    title: "What VO2 Max Means",
                    systemImage: "lungs.fill",
                    paragraphs: [
                        "VO2 Max estimates the maximum oxygen your body can use during hard exercise. Higher values generally reflect stronger cardiorespiratory fitness.",
                        "Wearable estimates are best used as a long-term direction, not as a lab-grade measurement or a daily readiness signal."
                    ],
                    titleSpacing: 12,
                    cornerRadius: 18
                )
                VO2EstimateContextPanel(detail: detail, points: displayPoints, timeframe: timeframe)
                VO2HowToPanel(hasEstimate: detail.latestEstimate != nil)
            }
        }
    }
}

private struct VO2SummaryPanel: View {
    let detail: VO2MaxMetricDetail
    let points: [MetricDisplayPoint]
    let timeframe: ScoreTimeframe

    private var values: [Double] {
        points.compactMap(\.value)
    }

    var body: some View {
        let latestText = detail.latestEstimate?.clean

        MetricHeroPanel(
            eyebrow: "Cardio fitness",
            headline: headline,
            value: latestText,
            unit: latestText == nil ? "" : "ml/kg/min",
            caption: "latest \(detail.latestEstimateDateText(in: points) ?? "estimate")",
            accent: HealthTheme.vo2Max,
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
        case .day: return "\(values.count)"
        case .week, .month: return "\(values.count) this \(timeframe.rawValue)"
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
        showsDayAxisLabels: false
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
            VO2EstimateChart(
                points: points,
                selectedPoint: selectedPoint,
                timeframe: timeframe,
                style: style,
                selectedID: selectedID
            )
        } emptyState: {
            VStack(spacing: 10) {
                Image(systemName: "figure.walk.motion")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.secondary)
                Text("No VO2 Max estimates in this range.")
                    .font(.subheadline.weight(.semibold))
                Text("Record an eligible outdoor walk, run, or hike with heart-rate data to generate estimates.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 180, alignment: .center)
        }
    }

    private var title: String {
        switch timeframe {
        case .day: return "VO2 Max"
        case .week: return "This Week's Estimates"
        case .month: return "Monthly Estimates"
        case .year: return "12-Month Trend"
        }
    }
}

private struct VO2EstimateChart: View {
    let points: [MetricDisplayPoint]
    let selectedPoint: MetricDisplayPoint?
    let timeframe: ScoreTimeframe
    let style: MetricLineStyle
    @Binding var selectedID: String?

    var body: some View {
        let bounds = style.bounds(points)

        InspectableChart(yAxisWidth: style.yAxisWidth) { x, plotWidth in
            selectedID = points.nearestID(to: x, width: plotWidth)
        } content: { plot in
            MetricLineScale(
                points: points,
                timeframe: timeframe,
                style: style,
                plot: plot,
                bounds: bounds
            )

            ForEach(Array(points.enumerated()), id: \.element.id) { index, point in
                if let value = point.value {
                    let isSelected = point.id == selectedPoint?.id
                    Circle()
                        .fill(isSelected ? HealthTheme.card : Color.green)
                        .frame(width: isSelected ? 13 : 8, height: isSelected ? 13 : 8)
                        .overlay(
                            Circle().stroke(Color.green, lineWidth: isSelected ? 3 : 0)
                        )
                        .position(SharedChartGeometry.location(
                            index: index,
                            count: points.count,
                            value: value,
                            bounds: bounds,
                            in: plot
                        ))
                        .accessibilityLabel(
                            "\(point.readoutLabel(for: timeframe)), VO2 Max \(value.clean)"
                        )
                }
            }

            if let selectedPoint, let index = points.index(of: selectedPoint) {
                ChartSelectionRule(
                    x: SharedChartGeometry.xPosition(index: index, count: points.count, in: plot),
                    plot: plot
                )
            }
        }
    }
}

private struct VO2EstimateContextPanel: View {
    let detail: VO2MaxMetricDetail
    let points: [MetricDisplayPoint]
    let timeframe: ScoreTimeframe

    private var values: [Double] {
        points.compactMap(\.value)
    }

    var body: some View {
        DetailSection(
            title: "Estimate context",
            systemImage: "waveform.path.ecg.rectangle",
            spacing: 12,
            cornerRadius: 18
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Text(contextText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                MetricSummaryRows(rows: [
                    ("Latest", latestText),
                    ("Best in range", values.max()?.clean),
                    ("Estimates", "\(values.count)"),
                    ("Coverage", coverageText),
                    ("Confidence", detail.summary.dataQuality?.displayTitle)
                ])
            }
        }
    }

    private var contextText: String {
        if values.isEmpty {
            return "VO2 Max is estimated from specific workouts, so missing days are normal. The useful signal is whether estimates appear over time and move directionally."
        }
        switch timeframe {
        case .day:
            return "VO2 Max is not usually a daily measurement."
        case .week:
            return "A week view is mainly useful for checking whether a recent eligible workout produced an estimate."
        case .month:
            return "Month-to-month movement is more useful than day-to-day noise because VO2 Max usually changes slowly."
        case .year:
            return "The yearly view is the clearest way to judge whether aerobic fitness is improving, stable, or drifting down."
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

private struct VO2HowToPanel: View {
    let hasEstimate: Bool

    var body: some View {
        DetailSection(
            title: hasEstimate ? "Keep Estimates Current" : "How To Get An Estimate",
            systemImage: "figure.run",
            spacing: 12,
            cornerRadius: 18
        ) {
            VStack(spacing: 10) {
                guidanceRow(
                    icon: "figure.walk",
                    title: "Use eligible outdoor cardio",
                    text: "Outdoor walks, runs, or hikes are the workouts most likely to produce estimates."
                )
                guidanceRow(
                    icon: "heart.fill",
                    title: "Wear heart-rate tracking",
                    text: "The estimate needs heart-rate and motion data from the workout."
                )
                guidanceRow(
                    icon: "calendar",
                    title: "Look for trend, not noise",
                    text: "VO2 Max changes slowly, so several estimates over weeks or months matter more than one reading."
                )
            }
        }
    }

    private func guidanceRow(icon: String, title: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            TintedCircleIcon(systemImage: icon, tint: .green)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.bold))
                Text(text)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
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

    static func detail(for timeframe: ScoreTimeframe) -> VO2MaxMetricDetail {
        let range: MetricDetailRange
        let values: [String: Double]
        let previousPeriodValue: Double
        let title: String
        switch timeframe {
        case .day:
            range = MetricDetailRange(start: "2026-06-22", end: "2026-06-22")
            values = ["2026-06-22": 48.2]
            previousPeriodValue = 48.0
            title = "VO2 Max"
        case .week:
            range = MetricDetailRange(start: "2026-06-22", end: "2026-06-28")
            values = ["2026-06-22": 48.2]
            previousPeriodValue = 48.0
            title = "Weekly VO2 Max"
        case .month:
            range = MetricDetailRange(start: "2026-06-01", end: "2026-06-30")
            values = ["2026-06-05": 47.8, "2026-06-14": 48.0, "2026-06-22": 48.2]
            previousPeriodValue = 47.6
            title = "Monthly VO2 Max"
        case .year:
            range = MetricDetailRange(start: "2026-01-01", end: "2026-12-31")
            values = [
                "2026-01-10": 46.4,
                "2026-02-21": 47.1,
                "2026-03-14": 47.6,
                "2026-04-18": 47.9,
                "2026-05-16": 48.0,
                "2026-06-22": 48.2
            ]
            previousPeriodValue = 45.7
            title = "Yearly VO2 Max"
        }

        let points = dateStrings(in: range).map { point(date: $0, value: values[$0]) }
        let estimates = points
            .filter { $0.value != nil }
            .map { MetricPoint(value: $0.value, date: $0.date) }
        let average = estimates.compactMap(\.value).average
        let change = estimates.last?.value.map { roundValue($0 - previousPeriodValue) }
        let missingDays = points.count - estimates.count

        return VO2MaxMetricDetail(
            metric: "vo2_max",
            unit: "ml_per_kg_min",
            timeframe: timeframe.rawValue,
            range: range,
            current: estimates.last,
            previous: estimates.dropLast().last,
            trend: MetricTrend(
                direction: "up",
                absoluteChange: change,
                percentChange: nil,
                windowAverage: average
            ),
            baseline: nil,
            summary: BaselineMetricSummary(
                title: title,
                primaryValue: average.map { roundValue($0) },
                latestValue: estimates.last?.value,
                previousPeriodValue: previousPeriodValue,
                baselineValue: nil,
                baselineLowerBound: nil,
                baselineUpperBound: nil,
                baselineRelation: "unknown",
                baselineDelta: nil,
                confidencePhase: nil,
                trend: "up",
                absoluteChange: change,
                validDays: estimates.count,
                missingDays: missingDays,
                periodDays: points.count,
                dataQuality: "strong"
            ),
            chart: MetricChart(kind: "daily_metric_baseline", points: points),
            distribution: BaselineMetricDistribution(
                withinCount: 0,
                belowCount: 0,
                aboveCount: 0,
                missingCount: missingDays,
                unknownCount: estimates.count,
                longestBelowStreak: 0
            ),
            coverage: MetricCoverage(
                expectedDays: points.count,
                validDays: estimates.count,
                completeness: roundValue(Double(estimates.count) / Double(points.count), places: 3),
                qualityCounts: ["strong": estimates.count, "missing": missingDays]
            ),
            series: points,
            dataQuality: "strong",
            higherIsBetter: true
        )
    }

    private static func point(date: String, value: Double?) -> BaselineMetricChartPoint {
        BaselineMetricChartPoint(
            date: date,
            value: value,
            unit: "ml_per_kg_min",
            dataQuality: value == nil ? "missing" : "strong",
            baselineValue: nil,
            baselineLowerBound: nil,
            baselineUpperBound: nil,
            comparison: "unknown"
        )
    }

    private static func dateStrings(in range: MetricDetailRange) -> [String] {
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

    private static func roundValue(_ value: Double, places: Int = 1) -> Double {
        let multiplier = pow(10, Double(places))
        return (value * multiplier).rounded() / multiplier
    }
}

#Preview("VO2 Max detail") {
    NavigationStack {
        VO2MaxDetailView(
            client: DashboardAPIClient(),
            previewDetail: VO2PreviewData.detail(for: .year)
        )
    }
}
