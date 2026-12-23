import SwiftUI

struct BaselineMetricPresentation {
    let title: String
    let dataName: String
    let unit: String
    let spokenUnit: String
    let eyebrow: String
    let accent: Color
    let headline: (_ relation: String?) -> String?
    var averageText: ((Double) -> String)?
    let rangeTitle: String
    let rangeText: (BaselineMetricSummary) -> String?
    let extraStat: (BaselineMetricDetail, [MetricDisplayPoint], ScoreTimeframe) -> MetricHeroStat
    let chartTitle: (ScoreTimeframe) -> String
    let line: MetricLineStyle
    let status: (MetricDisplayPoint) -> MetricStatus
    var markColor: ((MetricDisplayPoint) -> Color)?
    let legend: [MetricStatus]
    var showsDayPattern = false
    let explanation: MetricExplanationPanel
    var context: BaselineMetricContext?
}

struct BaselineMetricContext {
    let title: String
    let systemImage: String
    let rows: (BaselineMetricDetail, [MetricDisplayPoint], ScoreTimeframe) -> [MetricSummaryItem]
}

struct BaselineMetricScreen: View {
    let client: DashboardAPIClient
    let resource: DetailResource
    let load: (Date, ScoreTimeframe) async throws -> BaselineMetricDetail
    var adjustPoint: (MetricDisplayPoint) -> MetricDisplayPoint = { $0 }
    let presentation: BaselineMetricPresentation

    var body: some View {
        MetricDetailScreen(
            title: presentation.title,
            metricName: presentation.title,
            timeframeAccessibilityLabel: "\(presentation.dataName.sentenceCased) timeframe",
            timeframes: [.week, .month, .year],
            initialTimeframe: .week,
            backendBaseURL: client.baseURL,
            cached: { client.cachedDetail(resource, date: $0, timeframe: $1) },
            load: load,
            prepare: { detail, timeframe in
                MetricDisplayPoint.points(
                    from: detail.chart.points,
                    timeframe: timeframe
                ).map(adjustPoint)
            }
        ) { detail, points, timeframe in
            VStack(alignment: .leading, spacing: 18) {
                BaselineSummaryPanel(
                    presentation: presentation,
                    detail: detail,
                    points: points,
                    timeframe: timeframe
                )
                BaselineChartPanel(presentation: presentation, points: points, timeframe: timeframe)
                presentation.explanation
                BaselinePatternPanel(
                    presentation: presentation,
                    points: points,
                    timeframe: timeframe
                )
                if let context = presentation.context {
                    DetailSection(
                        title: context.title,
                        systemImage: context.systemImage,
                        spacing: 12,
                        cornerRadius: 18
                    ) {
                        MetricSummaryRows(rows: context.rows(detail, points, timeframe))
                    }
                }
            }
        }
    }
}

private struct BaselineSummaryPanel: View {
    let presentation: BaselineMetricPresentation
    let detail: BaselineMetricDetail
    let points: [MetricDisplayPoint]
    let timeframe: ScoreTimeframe

    var body: some View {
        let summary = detail.summary
        let average = summary.primaryValue.map(presentation.averageText ?? presentation.line.text)
        let spokenAverage = "\(average ?? "no value") \(presentation.spokenUnit)"

        MetricHeroPanel(
            eyebrow: presentation.eyebrow,
            headline: presentation.headline(summary.baselineRelation) ?? "Building baseline",
            value: average,
            unit: presentation.unit,
            caption: timeframe == .year ? "monthly avg" : "period avg",
            accent: presentation.accent,
            stats: [
                MetricHeroStat(
                    title: presentation.rangeTitle,
                    value: presentation.rangeText(summary) ?? "--"
                ),
                MetricHeroStat(title: "Trend", value: metricHeroTrendText(summary.trend)),
                presentation.extraStat(detail, points, timeframe)
            ],
            accessibilityLabel: "Average \(presentation.dataName) \(spokenAverage)"
        )
    }
}

private struct BaselineChartPanel: View {
    let presentation: BaselineMetricPresentation
    let points: [MetricDisplayPoint]
    let timeframe: ScoreTimeframe

    var body: some View {
        MetricLinePanel(
            title: presentation.chartTitle(timeframe),
            points: points,
            timeframe: timeframe,
            unit: presentation.unit,
            text: presentation.line.text,
            status: presentation.status
        ) { selectedPoint, selectedID in
            MetricLineChart(
                points: points,
                selectedPoint: selectedPoint,
                timeframe: timeframe,
                style: presentation.line,
                markColor: presentation.markColor ?? { presentation.status($0).color },
                spokenValue: { value in
                    "\(presentation.dataName) \(presentation.line.text(value)) \(presentation.spokenUnit)"
                },
                selectedID: selectedID
            )
        } emptyState: {
            Text("No \(presentation.dataName) data was detected for this timeframe.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 160, alignment: .center)
        }
    }
}

private struct BaselinePatternPanel: View {
    let presentation: BaselineMetricPresentation
    let points: [MetricDisplayPoint]
    let timeframe: ScoreTimeframe

    var body: some View {
        DetailSection(
            title: timeframe == .day ? "Pattern" : "\(timeframe.title) Pattern",
            systemImage: "square.grid.3x3"
        ) {
            if points.isEmpty {
                Text("No \(presentation.dataName) data was detected for this timeframe.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                if timeframe != .day || presentation.showsDayPattern {
                    MetricPatternDots(dots: points.map(dot), timeframe: timeframe)
                }
                MetricLegend(items: presentation.legend)
            }
        }
    }

    private func dot(for point: MetricDisplayPoint) -> MetricPatternDot {
        let status = point.value == nil ? .missing : presentation.status(point)
        return MetricPatternDot(
            id: point.id,
            label: point.axisLabel(for: timeframe),
            color: status.color,
            accessibilityLabel: "\(point.readoutLabel(for: timeframe)), \(status.title)"
        )
    }
}

extension BaselineMetricSummary {
    var confidenceText: String? {
        confidencePhase?.displayTitle ?? dataQuality?.displayTitle
    }

    func recordedText(_ unit: String) -> String? {
        guard let validDays, let periodDays else { return nil }
        return "\(validDays) / \(periodDays) \(unit)"
    }

    func wholeRangeText(unit: String) -> String? {
        metricHeroWholeRangeText(lower: baselineLowerBound, upper: baselineUpperBound, unit: unit)
    }
}
