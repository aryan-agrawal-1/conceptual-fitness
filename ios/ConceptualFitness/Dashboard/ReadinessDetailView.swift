import SwiftUI

struct ReadinessDetailView: View {
    let client: DashboardAPIClient

    var body: some View {
        MetricDetailScreen(
            title: "Readiness",
            metricName: "Readiness",
            timeframeAccessibilityLabel: "Readiness timeframe",
            timeframes: ScoreTimeframe.allCases,
            initialTimeframe: .week,
            backendBaseURL: client.baseURL,
            cached: { client.cachedDetail(.readiness, date: $0, timeframe: $1) },
            load: client.loadReadinessDetail
        ) { detail, timeframe in
            VStack(alignment: .leading, spacing: 18) {
                ReadinessSummaryPanel(detail: detail)
                ScoreExplanationPanel(text: "Readiness is a 0-100 snapshot of how prepared your body looks for training today. Higher scores suggest you may tolerate more stress, while lower scores suggest giving recovery more priority.")
                ReadinessChartPanel(detail: detail, timeframe: timeframe)
                if timeframe != .day {
                    ScoreDriverPanel(
                        title: "Average drivers",
                        items: detail.components.averageItems,
                        emptyText: "Readiness drivers will appear when recovery data is available.",
                        style: readinessComponentStyle
                    )
                }
                ReadinessContextPanel(context: detail.context, timeframe: timeframe)
                if !detail.reasons.isEmpty {
                    ScoreReasonsPanel(reasons: detail.reasons, text: readinessReasonText)
                }
            }
        }
    }
}

private struct ReadinessSummaryPanel: View {
    let detail: ReadinessDetail

    private var isDay: Bool { detail.timeframe == "day" }

    var body: some View {
        let summary = detail.summary
        let score = summary.primaryValue?.clean

        MetricHeroPanel(
            eyebrow: "Recovery lens",
            headline: summary.readinessBand?.displayTitle ?? summary.title ?? "Readiness",
            value: score,
            unit: "",
            caption: isDay ? "today" : "average",
            accent: HealthTheme.readiness,
            stats: isDay ? dayStats : periodStats,
            ring: MetricHeroRing(
                value: score,
                unit: "",
                caption: isDay ? "score" : "avg score",
                progress: scoreProgress(summary.primaryValue),
                tint: HealthTheme.readiness,
                accessibilityLabel: "Readiness score \(score ?? "no score")"
            ),
            accessibilityLabel: "Readiness \(score ?? "no score")"
        )
    }

    private var dayStats: [MetricHeroStat] {
        let context = detail.context
        return [
            MetricHeroStat(
                title: "Sleep debt",
                value: sleepDebtText(context.sleepDebtValue) ?? "--"
            ),
            MetricHeroStat(
                title: "HRV",
                value: scoreBaselineText(context.hrvBaselineRelation) ?? "--"
            ),
            MetricHeroStat(
                title: "RHR",
                value: scoreBaselineText(context.rhrBaselineRelation) ?? "--"
            )
        ]
    }

    private var periodStats: [MetricHeroStat] {
        let summary = detail.summary
        return [
            MetricHeroStat(title: "Trend", value: summary.trend?.displayTitle ?? "--"),
            MetricHeroStat(title: "High days", value: summary.highDays.map(String.init) ?? "--"),
            MetricHeroStat(title: "Low days", value: summary.lowDays.map(String.init) ?? "--")
        ]
    }
}

private struct ReadinessChartPanel: View {
    let detail: ReadinessDetail
    let timeframe: ScoreTimeframe

    var body: some View {
        DetailSection(title: chartTitle, systemImage: nil) {
            if detail.chart.kind == "component_scores" {
                ScoreComponentRows(items: detail.components.items, style: readinessComponentStyle)
                    .frame(minHeight: 214)
            } else if detail.chart.kind == "monthly_average_scores" {
                ScoreBarChart(bars: detail.chart.points.map(monthlyBar), style: monthlyStyle)
                    .frame(height: 210)
            } else {
                ReadinessLineChart(points: detail.chart.points, timeframe: timeframe)
                    .frame(height: timeframe == .month ? 250 : 220)
            }
        }
    }

    private var chartTitle: String {
        switch detail.chart.kind {
        case "component_scores": return "Today's drivers"
        case "monthly_average_scores": return "Monthly readiness"
        default: return timeframe == .month ? "Daily readiness" : "Weekly pattern"
        }
    }

    private let monthlyStyle = ScoreBarStyle(
        outlinesSelection: true,
        fullBarHeight: { $0 * 0.68 },
        emptyText: "Tap a month to inspect its average."
    )

    private func monthlyBar(for point: ReadinessChartPoint) -> ScoreBar {
        let label = point.label(for: .year)
        let score = point.averageScore
        return ScoreBar(
            id: point.id,
            axisLabel: label,
            value: score,
            fraction: (score ?? 0) / 100,
            color: monthlyColor(for: score),
            opacity: score == nil ? 0.22 : 1,
            readout: score.map {
                ScoreReadoutText(value: "\($0.clean) avg", detail: point.readoutLabel(for: .year))
            },
            accessibilityLabel: "\(label), average readiness \(score?.clean ?? "no data")"
        )
    }

    private func monthlyColor(for score: Double?) -> Color {
        guard let score else { return .secondary }
        if score >= 80 { return .green }
        if score >= 60 { return .blue }
        return .red
    }
}

private struct ReadinessLineChart: View {
    let points: [ReadinessChartPoint]
    let timeframe: ScoreTimeframe
    @State private var selectedID: String?

    private let bounds = 0.0...100.0

    private var selectedPoint: ReadinessChartPoint? {
        points.first { $0.id == selectedID } ?? points.last
    }

    init(points: [ReadinessChartPoint], timeframe: ScoreTimeframe) {
        self.points = points.filter { $0.score != nil }
        self.timeframe = timeframe
    }

    var body: some View {
        let selectedPoint = self.selectedPoint

        VStack(alignment: .leading, spacing: 14) {
            ScoreReadout(
                text: selectedPoint.flatMap { point in
                    point.score.map {
                        ScoreReadoutText(
                            value: $0.clean,
                            detail: point.readoutLabel(for: timeframe)
                        )
                    }
                },
                detailScale: 0.75,
                emptyText: "No readiness scores in this range yet."
            )

            GeometryReader { proxy in
                let plot = CGRect(
                    x: 0,
                    y: 18,
                    width: max(1, proxy.size.width - 40),
                    height: max(1, proxy.size.height - 54)
                )

                ZStack(alignment: .topLeading) {
                    thresholdLine(value: 80, title: "High", width: proxy.size.width, plot: plot)
                    thresholdLine(value: 60, title: "Low", width: proxy.size.width, plot: plot)

                    MetricLineShape(
                        values: points.map(plottedScore),
                        bounds: bounds,
                        connectsGaps: true
                    )
                    .path(in: plot)
                    .stroke(
                        Color.blue.gradient,
                        style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round)
                    )

                    if let index = points.firstIndex(where: { $0.id == selectedPoint?.id }) {
                        ChartInspectionLine(
                            x: SharedChartGeometry.xPosition(
                                index: index,
                                count: points.count,
                                in: plot
                            ),
                            top: plot.minY,
                            height: plot.height
                        )
                    }

                    ForEach(Array(points.enumerated()), id: \.element.id) { index, point in
                        mark(
                            for: point,
                            isSelected: point.id == selectedPoint?.id,
                            location: SharedChartGeometry.location(
                                index: index,
                                count: points.count,
                                value: plottedScore(of: point),
                                bounds: bounds,
                                in: plot
                            ),
                            chartSize: proxy.size
                        )
                    }

                    axisLabels(in: plot)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            selectPoint(atX: value.location.x, width: plot.width)
                        }
                )
            }
        }
    }

    private func mark(
        for point: ReadinessChartPoint,
        isSelected: Bool,
        location: CGPoint,
        chartSize: CGSize
    ) -> some View {
        ChartMark(key: ChartMarkKey(
            id: point.id,
            isSelected: isSelected,
            value: point.score,
            band: point.readinessBand,
            markCount: points.count,
            geometry: CGRect(origin: location, size: chartSize)
        )) {
            let color = bandColor(point.readinessBand)
            let isMonth = timeframe == .month
            let diameter: CGFloat = isMonth ? (isSelected ? 9 : 6) : (isSelected ? 12 : 8)
            let strokeWidth: CGFloat = isMonth ? (isSelected ? 2 : 1.25) : (isSelected ? 2.5 : 1.75)

            Button {
                selectedID = point.id
            } label: {
                Circle()
                    .fill(isSelected ? color : HealthTheme.card)
                    .overlay {
                        Circle()
                            .stroke(color, lineWidth: strokeWidth)
                    }
                    .frame(width: diameter, height: diameter)
            }
            .buttonStyle(.plain)
            .position(location)
            .accessibilityLabel(
                "\(point.label(for: timeframe)), readiness \(point.score?.clean ?? "--")"
            )
        }
    }

    private func axisLabels(in plot: CGRect) -> some View {
        let labelled = labelledPoints
        return ForEach(Array(labelled.enumerated()), id: \.element.id) { index, point in
            Text(point.label(for: timeframe))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .position(
                    x: SharedChartGeometry.xPosition(index: index, count: labelled.count, in: plot),
                    y: plot.maxY + 20
                )
        }
    }

    private func thresholdLine(
        value: Double,
        title: String,
        width: CGFloat,
        plot: CGRect
    ) -> some View {
        let y = SharedChartGeometry.yPosition(value: value, bounds: bounds, in: plot)
        return ZStack(alignment: .topLeading) {
            DashedChartLine(
                start: CGPoint(x: 0, y: y),
                end: CGPoint(x: width - 40, y: y),
                style: .secondary.opacity(0.28),
                dash: [4, 4]
            )

            Text(title)
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
                .position(x: width - 17, y: y)
        }
    }

    private var labelledPoints: [ReadinessChartPoint] {
        guard timeframe == .month, points.count > 10 else { return points }
        return points.enumerated().compactMap { index, point in
            index % 5 == 0 || index == points.count - 1 ? point : nil
        }
    }

    private func plottedScore(of point: ReadinessChartPoint) -> Double {
        min(max(point.score ?? 0, bounds.lowerBound), bounds.upperBound)
    }

    private func bandColor(_ band: String?) -> Color {
        switch band {
        case "high": return .green
        case "medium": return .blue
        case "low": return .red
        default: return .secondary
        }
    }

    private func selectPoint(atX x: CGFloat, width: CGFloat) {
        guard let index = SharedChartGeometry.nearestIndex(to: x, width: width, count: points.count) else {
            return
        }
        selectedID = points[index].id
    }
}

private struct ReadinessContextPanel: View {
    let context: ReadinessContext
    let timeframe: ScoreTimeframe

    var body: some View {
        ScoreSection(title: "Recovery context", systemImage: "waveform.path.ecg") {
            MetricSummaryRows(rows: rows)
        }
    }

    private var rows: [MetricSummaryItem] {
        let debtPeriod = timeframe == .day || timeframe == .week ? "7d" : timeframe.rawValue
        var rows: [MetricSummaryItem] = [
            ("Sleep debt (\(debtPeriod))", sleepDebtText(context.sleepDebtValue)),
            ("HRV", scoreBaselineText(context.hrvBaselineRelation)),
            ("Resting HR", scoreBaselineText(context.rhrBaselineRelation)),
            ("Recent load ratio", context.loadRatio.map { "\($0.clean)x" })
        ]
        if timeframe == .day {
            rows.append(("Yesterday load", context.yesterdayLoad?.clean))
        }
        return rows + [("Confidence", context.confidencePhase?.displayTitle)]
    }
}

extension ReadinessChartPoint: ScoreChartPoint {}

private extension ReadinessChartPoint {
    func label(for timeframe: ScoreTimeframe) -> String {
        dateLabel(for: timeframe) ?? label ?? "--"
    }

    func readoutLabel(for timeframe: ScoreTimeframe) -> String {
        dateReadoutLabel(for: timeframe) ?? label(for: timeframe)
    }
}

private func readinessComponentStyle(for key: String) -> ScoreComponentStyle {
    switch key {
    case "sleep_adequacy_debt": return (.indigo, "bed.double.fill")
    case "autonomic_recovery": return (.teal, "heart.fill")
    case "recent_load_fit": return (.orange, "figure.run")
    case "illness_anomaly_context": return (.red, "cross.case.fill")
    case "confidence": return (.blue, "checkmark.seal.fill")
    default: return (.secondary, "circle.fill")
    }
}

private func readinessReasonText(_ reason: ScoreReason) -> String {
    let text = reason.message ?? reason.code?.displayTitle ?? "Readiness changed."
    return text.replacingOccurrences(of: "_", with: " ")
}

private func sleepDebtText(_ minutes: Double?) -> String? {
    minutes.map { "\(round($0 / 60 * 10) / 10)h" }
}

#Preview {
    NavigationStack {
        ReadinessDetailView(client: DashboardAPIClient())
    }
}
