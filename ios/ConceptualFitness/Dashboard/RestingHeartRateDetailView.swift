import SwiftUI

struct RestingHeartRateDetailView: View {
    let client: DashboardAPIClient

    var body: some View {
        BaselineMetricScreen(
            client: client,
            resource: .restingHeartRate,
            load: client.loadRestingHeartRateDetail,
            presentation: presentation
        )
    }

    private var presentation: BaselineMetricPresentation {
        let relations = MetricRelations(
            below: MetricStatus(title: "Lower", color: .green),
            normal: MetricStatus(title: "In range", color: .blue),
            above: MetricStatus(title: "Elevated", color: .orange)
        )
        return BaselineMetricPresentation(
            title: "Resting HR",
            dataName: "resting heart rate",
            unit: "bpm",
            spokenUnit: "beats per minute",
            eyebrow: "Your recovery",
            accent: HealthTheme.heartRate,
            headline: {
                metricRelationText(
                    $0,
                    below: "Below baseline",
                    normal: "Steady baseline",
                    above: "Running high"
                )
            },
            averageText: { String(Int($0.rounded())) },
            rangeTitle: "Baseline",
            rangeText: { $0.wholeRangeText(unit: "bpm") },
            extraStat: { detail, _, _ in
                MetricHeroStat(
                    title: "Recorded",
                    value: detail.summary.recordedText("days") ?? "--"
                )
            },
            chartTitle: { timeframe in
                switch timeframe {
                case .day: return "Resting HR"
                case .week, .month: return "Daily resting HR"
                case .year: return "Monthly resting HR"
                }
            },
            line: MetricLineStyle(
                color: .red,
                band: MetricLineBand(color: .teal),
                bounds: { $0.paddedBounds(minimumSpan: 8, padding: 0.18).roundedOutward(to: 2) },
                text: \.clean
            ),
            status: { relations.status(for: $0.comparison) },
            markColor: { _ in .red },
            legend: relations.legend,
            explanation: MetricExplanationPanel(
                title: "What Resting HR Means",
                systemImage: "heart.fill",
                paragraphs: [
                    "Resting heart rate is your heart rate at rest.",
                    "Elevated resting HR can show up with stress, poor sleep, illness, dehydration, alcohol, or unusual training load."
                ]
            ),
            context: BaselineMetricContext(
                title: "Recovery context",
                systemImage: "waveform.path.ecg",
                rows: contextRows
            )
        )
    }

    private func contextRows(
        detail: BaselineMetricDetail,
        points: [MetricDisplayPoint],
        timeframe: ScoreTimeframe
    ) -> [MetricSummaryItem] {
        let interpretation = metricRelationText(
            detail.summary.baselineRelation,
            below: "Lower than baseline",
            normal: "Within baseline",
            above: timeframe == .week ? "Watch for persistence" : "Elevated vs baseline"
        )
        return [
            ("Interpretation", interpretation),
            ("Elevated days", detail.distribution.aboveCount.map(String.init)),
            ("In range days", detail.distribution.withinCount.map(String.init)),
            ("Lower days", detail.distribution.belowCount.map(String.init)),
            ("Missing days", detail.distribution.missingCount.map(String.init)),
            ("Confidence", detail.summary.confidencePhase?.displayTitle)
        ]
    }
}

#Preview {
    NavigationStack {
        RestingHeartRateDetailView(client: DashboardAPIClient())
    }
}
