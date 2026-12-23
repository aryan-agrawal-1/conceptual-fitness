import SwiftUI

struct RespiratoryRateDetailView: View {
    let client: DashboardAPIClient

    var body: some View {
        BaselineMetricScreen(
            client: client,
            resource: .respiratoryRate,
            load: client.loadRespiratoryRateDetail,
            presentation: presentation
        )
    }

    private var presentation: BaselineMetricPresentation {
        let relations = MetricRelations(
            below: MetricStatus(title: "Lower", color: .blue),
            normal: MetricStatus(title: "In range", color: .teal),
            above: MetricStatus(title: "Elevated", color: .orange)
        )
        return BaselineMetricPresentation(
            title: "Respiratory Rate",
            dataName: "respiratory rate",
            unit: "br/min",
            spokenUnit: "breaths per minute",
            eyebrow: "Overnight breathing",
            accent: HealthTheme.respiratoryRate,
            headline: {
                metricRelationText(
                    $0,
                    below: "Below usual",
                    normal: "Breathing steady",
                    above: "Elevated"
                )
            },
            rangeTitle: "Usual range",
            rangeText: { $0.wholeRangeText(unit: "br/min") },
            extraStat: { detail, points, timeframe in
                let recorded = timeframe == .year
                    ? "\(points.count - points.missingCount) / \(points.count) months"
                    : detail.summary.recordedText("nights")
                return MetricHeroStat(title: "Recorded", value: recorded ?? "--")
            },
            chartTitle: { timeframe in
                switch timeframe {
                case .day: return "Respiratory rate"
                case .week: return "Nightly respiratory rate"
                case .month: return "Daily respiratory rate"
                case .year: return "Monthly respiratory rate"
                }
            },
            line: MetricLineStyle(
                color: .teal,
                band: MetricLineBand(color: .teal),
                bounds: { $0.paddedBounds(minimumSpan: 4, padding: 0.22).roundedOutward(to: 1) },
                text: { String(format: "%.1f", $0) }
            ),
            status: { relations.status(for: $0.comparison) },
            legend: relations.legend,
            explanation: MetricExplanationPanel(
                title: "What Respiratory Rate Means",
                systemImage: "wind",
                paragraphs: [
                    "Respiratory rate is the number of breaths you take per minute, usually measured during sleep.",
                    "It is typically stable night to night, so sustained increases from your usual range can appear with stress, illness, alcohol, poor sleep, altitude, or heavy training."
                ]
            ),
            context: BaselineMetricContext(
                title: "Breathing context",
                systemImage: "wind",
                rows: contextRows
            )
        )
    }

    private func contextRows(
        detail: BaselineMetricDetail,
        points: [MetricDisplayPoint],
        timeframe: ScoreTimeframe
    ) -> [MetricSummaryItem] {
        let period = timeframe == .year ? "months" : "nights"
        let elevatedCount = points.count(where: "above")
        let longestElevatedStreak = points.longestStreak(where: \.isAbove)

        var interpretation: String {
            if points.isEmpty || points.missingCount > points.count / 2 {
                return "Limited data"
            }
            if timeframe != .year, longestElevatedStreak >= 2 {
                return "Repeated elevated nights"
            }
            if elevatedCount > 0 {
                return "Some elevated \(period)"
            }
            return metricRelationText(
                detail.summary.baselineRelation,
                below: "Lower than usual",
                normal: "Within usual range",
                above: "Elevated vs baseline"
            ) ?? "No baseline yet"
        }

        var rows: [MetricSummaryItem] = [
            ("Interpretation", interpretation),
            ("Elevated \(period)", "\(elevatedCount)"),
            ("In range \(period)", "\(points.count(where: "normal"))"),
            ("Lower \(period)", "\(points.count(where: "below"))")
        ]
        if timeframe != .year {
            rows.append(("Longest elevated streak", "\(longestElevatedStreak)"))
        }
        return rows + [
            ("Missing \(period)", "\(points.missingCount)"),
            ("Confidence", detail.summary.confidenceText)
        ]
    }
}

#Preview {
    NavigationStack {
        RespiratoryRateDetailView(client: DashboardAPIClient())
    }
}
