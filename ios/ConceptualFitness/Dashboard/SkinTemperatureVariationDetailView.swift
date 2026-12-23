import SwiftUI

struct SkinTemperatureVariationDetailView: View {
    @Environment(\.profileUnits) private var units
    let client: DashboardAPIClient

    private let usualRange = -0.3...0.3

    var body: some View {
        BaselineMetricScreen(
            client: client,
            resource: .skinTemperatureVariation,
            load: client.loadSkinTemperatureVariationDetail,
            adjustPoint: { $0.fillingBaseline(value: 0, range: usualRange) },
            presentation: presentation
        )
    }

    private var presentation: BaselineMetricPresentation {
        let relations = MetricRelations(
            below: MetricStatus(title: "Lower", color: .cyan),
            normal: MetricStatus(title: "In range", color: .teal),
            above: MetricStatus(title: "Elevated", color: .orange)
        )
        return BaselineMetricPresentation(
            title: "Skin Temp Variation",
            dataName: "skin temperature variation",
            unit: units.temperatureSymbol,
            spokenUnit: units.temperatureName,
            eyebrow: "Body temperature",
            accent: HealthTheme.skinTemperature,
            headline: {
                metricRelationText(
                    $0,
                    below: "Running cool",
                    normal: "In range",
                    above: "Running warm"
                )
            },
            rangeTitle: "Baseline",
            rangeText: { summary in
                let lower = temperatureText(summary.baselineLowerBound ?? usualRange.lowerBound)
                let upper = temperatureText(summary.baselineUpperBound ?? usualRange.upperBound)
                return "\(lower) to \(upper) \(units.temperatureSymbol)"
            },
            extraStat: { detail, _, _ in
                MetricHeroStat(
                    title: "Recorded",
                    value: detail.summary.recordedText("nights") ?? "--"
                )
            },
            chartTitle: { timeframe in
                switch timeframe {
                case .day: return "Temperature variation"
                case .week: return "Nightly variation"
                case .month: return "Daily variation"
                case .year: return "Monthly variation"
                }
            },
            line: MetricLineStyle(
                yAxisWidth: 42,
                color: .orange,
                band: MetricLineBand(
                    color: .teal,
                    fillOpacity: 0.15,
                    lineOpacity: 0.48,
                    lineWidth: 1.5
                ),
                bounds: { points in
                    points
                        .paddedBounds(
                            including: points.compactMap(\.baselineValue) + [0],
                            minimumSpan: 1,
                            padding: 0.18
                        )
                        .roundedOutward(to: 0.5)
                },
                text: temperatureText,
                referenceValue: 0
            ),
            status: { relations.status(for: $0.comparison) },
            legend: relations.legend,
            explanation: MetricExplanationPanel(
                title: "What Skin Temp Variation Means",
                systemImage: "thermometer",
                paragraphs: [
                    "Skin temperature variation shows how your overnight skin temperature differed from your usual pattern.",
                    "Sustained elevation can appear with illness, poor recovery, alcohol, late meals, travel, hormonal changes, or a warm sleep environment."
                ]
            ),
            context: BaselineMetricContext(
                title: "Temperature context",
                systemImage: "thermometer.medium",
                rows: contextRows
            )
        )
    }

    private func temperatureText(_ value: Double) -> String {
        units.temperatureVariationText(value) ?? "--"
    }

    private func contextRows(
        detail: BaselineMetricDetail,
        points: [MetricDisplayPoint],
        timeframe: ScoreTimeframe
    ) -> [MetricSummaryItem] {
        let period = timeframe == .year ? "months" : "nights"
        let elevatedCount = points.count(where: "above")
        let longestElevatedStreak = points.longestStreak(where: \.isAbove)

        var interpretation: String? {
            if points.missingCount > points.count / 2 {
                return "Limited data"
            }
            if timeframe != .year, longestElevatedStreak >= 2 {
                return "Persistent elevation"
            }
            return metricRelationText(
                detail.summary.baselineRelation,
                below: "Lower than usual",
                normal: "Within usual range",
                above: timeframe == .year ? "Warmer than usual" : "Elevated vs usual"
            ) ?? (elevatedCount > 0 ? "Some elevated nights" : nil)
        }

        return [
            ("Interpretation", interpretation),
            ("Elevated \(period)", "\(elevatedCount)"),
            timeframe == .year
                ? ("Most elevated month", mostElevatedText(in: points))
                : ("Longest elevated streak", "\(longestElevatedStreak)"),
            ("In range \(period)", "\(points.count(where: "normal"))"),
            ("Lower \(period)", "\(points.count(where: "below"))"),
            ("Missing \(period)", "\(points.missingCount)"),
            ("Confidence", detail.summary.confidenceText)
        ]
    }

    private func mostElevatedText(in points: [MetricDisplayPoint]) -> String? {
        points
            .compactMap { point in point.value.map { (point: point, value: $0) } }
            .max { $0.value < $1.value }
            .map { best in
                let month = best.point.axisLabel(for: .year)
                return "\(month) \(temperatureText(best.value)) \(units.temperatureSymbol)"
            }
    }
}

private extension MetricDisplayPoint {
    func fillingBaseline(
        value defaultValue: Double,
        range: ClosedRange<Double>
    ) -> MetricDisplayPoint {
        let lower = baselineLowerBound ?? range.lowerBound
        let upper = baselineUpperBound ?? range.upperBound
        let isKnown = ["below", "normal", "above"].contains(comparison)
        return MetricDisplayPoint(
            id: id,
            date: date,
            value: value,
            baselineValue: baselineValue ?? defaultValue,
            baselineLowerBound: lower,
            baselineUpperBound: upper,
            comparison: isKnown ? comparison : Self.comparison(
                for: value,
                lower: lower,
                upper: upper
            ),
            sampleCount: sampleCount
        )
    }
}

#Preview {
    NavigationStack {
        SkinTemperatureVariationDetailView(client: DashboardAPIClient())
    }
}
