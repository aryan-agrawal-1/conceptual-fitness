import SwiftUI

struct OxygenSaturationDetailView: View {
    let client: DashboardAPIClient

    private let normalThreshold = 96.0
    private let lowThreshold = 94.0
    private let veryLowThreshold = 92.0
    private let relations = MetricRelations(
        below: MetricStatus(title: "Below usual", color: .blue),
        normal: MetricStatus(title: "In range", color: .cyan),
        above: MetricStatus(title: "Above usual", color: .teal)
    )

    var body: some View {
        BaselineMetricScreen(
            client: client,
            resource: .oxygenSaturation,
            load: client.loadOxygenSaturationDetail,
            presentation: presentation
        )
    }

    private var presentation: BaselineMetricPresentation {
        BaselineMetricPresentation(
            title: "SpO2",
            dataName: "SpO2",
            unit: "%",
            spokenUnit: "percent",
            eyebrow: "Blood oxygen",
            accent: HealthTheme.oxygenSaturation,
            headline: {
                metricRelationText(
                    $0,
                    below: "Below usual",
                    normal: "In range",
                    above: "Above usual"
                )
            },
            rangeTitle: "Usual range",
            rangeText: { $0.wholeRangeText(unit: "%") },
            extraStat: { _, points, timeframe in
                MetricHeroStat(
                    title: timeframe == .year ? "Low months" : "Low days",
                    value: "\(points.filter(isLow).count)"
                )
            },
            chartTitle: { timeframe in
                switch timeframe {
                case .day: return "SpO2"
                case .week, .month: return "Daily SpO2"
                case .year: return "Monthly SpO2"
                }
            },
            line: lineStyle,
            status: status,
            legend: [
                relations.normal,
                relations.below,
                MetricStatus(title: "Low", color: .orange),
                .missing
            ],
            explanation: MetricExplanationPanel(
                title: "What SpO2 Means",
                systemImage: "lungs.fill",
                paragraphs: [
                    "SpO2 estimates the percentage of oxygen carried in your blood.",
                    "Most healthy readings sit in the mid-to-high 90s. Occasional wearable dips can happen, so repeated low readings matter more than one point."
                ]
            ),
            context: BaselineMetricContext(
                title: "Breathing context",
                systemImage: "lungs.fill",
                rows: contextRows
            )
        )
    }

    private var lineStyle: MetricLineStyle {
        MetricLineStyle(
            color: .cyan,
            band: MetricLineBand(color: .cyan),
            bounds: { points in
                let values = points.paddedBounds(
                    including: [normalThreshold, lowThreshold, veryLowThreshold],
                    minimumSpan: 0,
                    padding: 0
                )
                return min(88, floor(values.lowerBound) - 1)...max(100, ceil(values.upperBound) + 1)
            },
            ticks: { [$0.upperBound, normalThreshold, lowThreshold, $0.lowerBound] },
            text: \.clean,
            rule: { tick in
                let isLowThreshold = tick == lowThreshold
                let color: Color = tick <= lowThreshold ? .orange : .primary
                return ChartGridRule(
                    color: color.opacity(isLowThreshold ? 0.22 : 0.08),
                    height: isLowThreshold ? 1.4 : 1
                )
            },
            shadedBelow: (lowThreshold, .orange.opacity(0.08))
        )
    }

    private func isLow(_ point: MetricDisplayPoint) -> Bool {
        point.value.map { $0 < lowThreshold } ?? false
    }

    private func status(of point: MetricDisplayPoint) -> MetricStatus {
        guard let value = point.value else { return .missing }
        if value < veryLowThreshold { return MetricStatus(title: "Very low", color: .red) }
        if value < lowThreshold { return MetricStatus(title: "Low", color: .orange) }
        return relations.status(for: point.comparison)
    }

    private func contextRows(
        detail: BaselineMetricDetail,
        points: [MetricDisplayPoint],
        timeframe: ScoreTimeframe
    ) -> [MetricSummaryItem] {
        let period = timeframe == .year ? "months" : "days"
        let lowCount = points.filter(isLow).count
        let longestLowStreak = points.longestStreak(where: isLow)

        var interpretation: String {
            if points.isEmpty || points.missingCount > points.count / 2 {
                return "Limited data"
            }
            if timeframe != .year, longestLowStreak >= 2 {
                return "Repeated low readings"
            }
            if lowCount > 0 {
                return "Some low \(period)"
            }
            return metricRelationText(
                detail.summary.baselineRelation,
                below: "Below usual, not low",
                normal: "Within usual range",
                above: "Above usual"
            ) ?? "No baseline yet"
        }

        var rows: [MetricSummaryItem] = [
            ("Interpretation", interpretation),
            ("Low \(period)", "\(lowCount)"),
            ("Below usual \(period)", "\(points.count(where: "below"))")
        ]
        if timeframe != .year {
            rows.append(("Longest low streak", "\(longestLowStreak)"))
        }
        return rows + [
            ("Missing \(period)", "\(points.missingCount)"),
            ("Confidence", detail.summary.confidenceText)
        ]
    }
}

#Preview {
    NavigationStack {
        OxygenSaturationDetailView(client: DashboardAPIClient())
    }
}
