import SwiftUI

struct StepsDetailView: View {
    let client: DashboardAPIClient

    private let dailyGoal = 10_000.0
    private let barColor = Color.blue.opacity(0.76)

    var body: some View {
        ActivityMetricScreen(
            client: client,
            resource: .steps,
            load: client.loadStepsDetail,
            presentation: presentation
        ) { detail, data, timeframe in
            let isDay = timeframe == .day
            let goalDays = isDay ? 1 : max(data.dailyValues.count, timeframe == .week ? 7 : 1)
            let goal = GoalProgress(
                total: isDay ? detail.summary.primaryValue : data.dailyValues.total,
                target: dailyGoal * Double(goalDays)
            )
            GoalSummaryPanel(
                eyebrow: "Movement",
                accent: HealthTheme.steps,
                goal: goal,
                isMissing: detail.summary.dataQuality == "missing" && !goal.isMet,
                dailyAverage: detail.summary.primaryValue,
                timeframe: timeframe,
                unit: isDay ? "steps" : "total",
                caption: isDay ? "today" : "period",
                ringUnit: isDay ? "steps" : "total",
                spokenUnit: "steps",
                text: wholeNumberText
            )
        }
    }

    private var presentation: ActivityMetricPresentation {
        ActivityMetricPresentation(
            title: "Steps",
            dataName: "step",
            tint: .blue,
            text: wholeNumberText,
            hourlyChartTitle: "Hourly Steps",
            dailyChartTitle: "Daily Steps",
            monthlyChartTitle: "Monthly Average",
            hourlySubtitle: "Hourly steps",
            dailySubtitle: { bar, _, _ in
                bar.value ?? 0 >= dailyGoal ? "Goal met" : "Below goal"
            },
            hourlyBars: MetricBarStyle(
                yAxisWidth: 38,
                barWidth: 4...14,
                emptyBarHeight: 3,
                color: { _, _ in barColor },
                defaultReadout: \.highest,
                text: wholeNumberText,
                tickText: compactNumberText
            ),
            dailyBars: MetricBarStyle(
                yAxisWidth: 38,
                barWidth: 5...16,
                goal: MetricBarGoal(value: dailyGoal, tolerance: 900),
                color: { _, _ in barColor },
                defaultReadout: \.latest,
                text: wholeNumberText,
                tickText: compactNumberText
            ),
            timelineTitle: "Movement Timeline",
            patternColor: { value, _ in
                guard let value else { return MetricStatus.missing.color }
                return value >= dailyGoal ? .green : .red
            },
            legend: MetricLegend(items: [
                MetricStatus(title: "Goal met", color: .green),
                MetricStatus(title: "Goal not met", color: .red),
                .missing
            ]),
            consistency: ActivityConsistency(
                title: "Goal & Consistency",
                totalTitle: { _ in "Period total" },
                countedDaysTitle: "Goal days",
                countsDay: { $0 >= dailyGoal },
                previousTitle: { _ in "Previous period" }
            )
        )
    }
}

#Preview {
    NavigationStack {
        StepsDetailView(client: DashboardAPIClient())
    }
}
