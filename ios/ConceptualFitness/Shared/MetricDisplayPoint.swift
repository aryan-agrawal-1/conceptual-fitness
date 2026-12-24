import SwiftUI

struct MetricDisplayPoint: Identifiable {
    let id: String
    let date: Date
    let value: Double?
    let baselineValue: Double?
    let baselineLowerBound: Double?
    let baselineUpperBound: Double?
    let comparison: String?
    let sampleCount: Int

    var isAbove: Bool {
        value != nil && comparison == "above"
    }

    func axisLabel(for timeframe: ScoreTimeframe) -> String {
        ScoreDateFormatters.axisLabel(for: date, timeframe: timeframe)
    }

    func readoutLabel(for timeframe: ScoreTimeframe) -> String {
        ScoreDateFormatters.readoutLabel(for: date, timeframe: timeframe, showsWeekday: true)
    }

    static func points(
        from rawPoints: [BaselineMetricChartPoint],
        timeframe: ScoreTimeframe,
        monthlyValue: KeyPath<[Double], Double?> = \.average
    ) -> [MetricDisplayPoint] {
        let elapsedPoints = rawPoints.elapsedByDate()
        guard timeframe == .year else {
            return elapsedPoints.map { date, point in
                MetricDisplayPoint(
                    id: point.id,
                    date: date,
                    value: point.value,
                    baselineValue: point.baselineValue,
                    baselineLowerBound: point.baselineLowerBound,
                    baselineUpperBound: point.baselineUpperBound,
                    comparison: point.comparison,
                    sampleCount: 1
                )
            }
        }

        return ScoreDateFormatters.groupedByMonth(elapsedPoints).map { month, points in
            let values = points.compactMap(\.value)
            let value = values[keyPath: monthlyValue]
            let lower = points.compactMap(\.baselineLowerBound).average
            let upper = points.compactMap(\.baselineUpperBound).average
            return MetricDisplayPoint(
                id: ScoreDateFormatters.apiDate.string(from: month),
                date: month,
                value: value,
                baselineValue: points.compactMap(\.baselineValue).average,
                baselineLowerBound: lower,
                baselineUpperBound: upper,
                comparison: comparison(for: value, lower: lower, upper: upper),
                sampleCount: values.count
            )
        }
    }

    static func comparison(for value: Double?, lower: Double?, upper: Double?) -> String {
        guard let value, let lower, let upper else { return "unknown" }
        if value < lower { return "below" }
        if value > upper { return "above" }
        return "normal"
    }
}

extension Array where Element == MetricDisplayPoint {
    var latest: MetricDisplayPoint? {
        last { $0.value != nil }
    }

    var missingCount: Int {
        filter { $0.value == nil }.count
    }

    func count(where comparison: String) -> Int {
        filter { $0.value != nil && $0.comparison == comparison }.count
    }

    func longestStreak(where matches: (MetricDisplayPoint) -> Bool) -> Int {
        var longest = 0
        var current = 0
        for point in self {
            current = matches(point) ? current + 1 : 0
            longest = Swift.max(longest, current)
        }
        return longest
    }

    func paddedBounds(
        including extraValues: [Double] = [],
        minimumSpan: Double,
        padding: Double
    ) -> ClosedRange<Double> {
        let values = extraValues + flatMap { point in
            [point.value, point.baselineLowerBound, point.baselineUpperBound].compactMap { $0 }
        }
        guard let minValue = values.min(), let maxValue = values.max() else { return 0...1 }
        let margin = Swift.max(maxValue - minValue, minimumSpan) * padding
        return (minValue - margin)...(maxValue + margin)
    }
}

extension Array where Element == Double {
    var total: Double {
        reduce(0, +)
    }

    var recordedTotal: Double? {
        isEmpty ? nil : total
    }

    var average: Double? {
        recordedTotal.map { $0 / Double(count) }
    }
}

struct MetricStatus: Identifiable {
    let title: String
    let color: Color

    var id: String { title }

    static let missing = MetricStatus(title: "Missing", color: .secondary.opacity(0.35))
}

struct MetricRelations {
    let below: MetricStatus
    let normal: MetricStatus
    let above: MetricStatus

    var legend: [MetricStatus] {
        [below, normal, above, .missing]
    }

    func status(for comparison: String?) -> MetricStatus {
        switch comparison {
        case "below": return below
        case "normal": return normal
        case "above": return above
        default: return MetricStatus(title: "No baseline", color: .secondary)
        }
    }
}

func metricRelationText(
    _ relation: String?,
    below: String,
    normal: String,
    above: String
) -> String? {
    switch relation {
    case "below": return below
    case "normal": return normal
    case "above": return above
    default: return nil
    }
}
