import SwiftUI

struct HRVDetailView: View {
    let client: DashboardAPIClient

    var body: some View {
        BaselineMetricScreen(
            client: client,
            resource: .heartRateVariability,
            load: client.loadHRVDetail,
            presentation: presentation
        )
    }

    private var presentation: BaselineMetricPresentation {
        let recovery = HealthTheme.color(for: .recovery)
        let relations = MetricRelations(
            below: MetricStatus(title: "Below baseline", color: HealthTheme.color(for: .caution)),
            normal: MetricStatus(title: "Within baseline", color: recovery),
            above: MetricStatus(title: "Above baseline", color: HealthTheme.color(for: .stable))
        )
        return BaselineMetricPresentation(
            title: "HRV",
            dataName: "HRV",
            unit: "ms",
            spokenUnit: "milliseconds",
            eyebrow: "Your recovery",
            accent: HealthTheme.hrv,
            headline: {
                metricRelationText(
                    $0,
                    below: "Needs care",
                    normal: "Recovering well",
                    above: "Above baseline"
                )
            },
            averageText: { String(Int($0.rounded())) },
            rangeTitle: "Baseline",
            rangeText: { $0.wholeRangeText(unit: "ms") },
            extraStat: { detail, _, timeframe in
                MetricHeroStat(
                    title: timeframe == .week ? "Vs. last week" : "Change",
                    value: metricHeroSignedChangeText(detail.summary.absoluteChange, unit: "ms")
                )
            },
            chartTitle: { timeframe in
                switch timeframe {
                case .day: return "HRV"
                case .week: return "Nightly HRV"
                case .month: return "Daily HRV"
                case .year: return "Monthly HRV"
                }
            },
            line: MetricLineStyle(
                color: recovery,
                band: MetricLineBand(color: recovery),
                bounds: { $0.paddedBounds(minimumSpan: 8, padding: 0.18).roundedOutward(to: 5) },
                text: \.clean
            ),
            status: { relations.status(for: $0.comparison) },
            markColor: { _ in recovery },
            legend: [
                MetricStatus(title: "Within", color: relations.normal.color),
                MetricStatus(title: "Below", color: relations.below.color),
                MetricStatus(title: "Above", color: relations.above.color),
                .missing
            ],
            showsDayPattern: true,
            explanation: MetricExplanationPanel(
                title: "What HRV Means",
                systemImage: "waveform.path.ecg",
                paragraphs: [
                    "HRV reflects variation between heartbeats and is often a useful recovery signal.",
                    "Higher-than-usual HRV can suggest good recovery, while sustained drops can show up with stress, illness, poor sleep, alcohol, or heavy training."
                ]
            )
        )
    }
}
