import SwiftUI

struct CaloriesBurnedDetailView: View {
    let client: DashboardAPIClient

    private let dailyGoal = 2_300.0
    private let missing = MetricStatus(title: "Missing", color: .primary.opacity(0.2))

    var body: some View {
        ActivityMetricScreen(
            client: client,
            resource: .totalCalories,
            load: client.loadCaloriesBurnedDetail,
            presentation: presentation
        ) { detail, data, timeframe in
            let isDay = timeframe == .day
            let goalDays = isDay ? 1 : max(detail.summary.periodDays ?? data.dailyValues.count, 1)
            GoalSummaryPanel(
                eyebrow: "Energy burn",
                accent: HealthTheme.calories,
                goal: GoalProgress(
                    total: isDay
                        ? detail.summary.latestValue ?? data.dailyValues.first
                        : data.dailyValues.recordedTotal,
                    target: dailyGoal * Double(goalDays)
                ),
                isMissing: detail.summary.dataQuality == "missing",
                dailyAverage: detail.summary.primaryValue,
                timeframe: timeframe,
                unit: "kcal",
                caption: isDay ? "today" : "period total",
                ringUnit: isDay ? "kcal" : "total",
                spokenUnit: "calories burned",
                text: caloriesText
            )
        }
    }

    private var presentation: ActivityMetricPresentation {
        ActivityMetricPresentation(
            title: "Calories Burned",
            metricName: "Calories",
            dataName: "calorie",
            tint: .orange,
            text: caloriesText,
            hourlyChartTitle: "Hourly Total Calories",
            dailyChartTitle: "Daily Total Calories",
            monthlyChartTitle: "Monthly Average",
            hourlySubtitle: "Hourly total burn",
            dailySubtitle: { bar, _, _ in
                bar.value ?? 0 >= dailyGoal ? "Goal met" : "Below goal"
            },
            hourlyBars: MetricBarStyle(
                yAxisWidth: 38,
                barWidth: 4...14,
                color: { _, _ in .orange.opacity(0.78) },
                defaultReadout: \.highest,
                defaultMarker: \.highest,
                text: caloriesText,
                tickText: compactNumberText
            ),
            dailyBars: MetricBarStyle(
                yAxisWidth: 40,
                barWidth: 5...16,
                goal: MetricBarGoal(
                    value: dailyGoal,
                    tolerance: 180,
                    rule: ChartGridRule(color: .green.opacity(0.3), height: 1.5)
                ),
                color: { value, _ in value >= dailyGoal ? .green : .orange },
                defaultReadout: \.latest,
                defaultMarker: \.latest,
                text: caloriesText,
                tickText: compactNumberText
            ),
            timelineTitle: "Burn Timeline",
            patternColor: { value, _ in
                guard let value else { return missing.color }
                return value >= dailyGoal ? .green : .orange
            },
            legend: MetricLegend(items: [
                MetricStatus(title: "Goal met", color: .green),
                MetricStatus(title: "Below goal", color: .orange),
                missing
            ]),
            consistency: ActivityConsistency(
                title: "Goal & Consistency",
                totalTitle: { _ in "Period total" },
                countedDaysTitle: "Goal days",
                countsDay: { $0 >= dailyGoal }
            )
        )
    }

    private func caloriesText(_ value: Double?) -> String {
        guard let value else { return "--" }
        return "\(wholeNumberText(value)) kcal"
    }
}
