import SwiftUI

struct MetricBarPoint: Identifiable {
    let id: String
    let axisLabel: String
    let readoutLabel: String
    let value: Double?

    static func hourly(from rawPoints: [StepsIntradayPoint]) -> [MetricBarPoint] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: rawPoints) { point -> Int in
            let start = DashboardFormatters.parseBackendDateTime(point.bucketStart)
            return start.map { calendar.component(.hour, from: $0) } ?? -1
        }
        return (0..<24).map { hour in
            let start = String(format: "%02d", hour)
            let end = String(format: "%02d", (hour + 1) % 24)
            return MetricBarPoint(
                id: "hour-\(hour)",
                axisLabel: start,
                readoutLabel: "\(start):00-\(end):00",
                value: grouped[hour]?.compactMap(\.value).total
            )
        }
    }

    static func daily(
        from points: [MetricDisplayPoint],
        timeframe: ScoreTimeframe
    ) -> [MetricBarPoint] {
        points.map { point in
            MetricBarPoint(
                id: point.id,
                axisLabel: point.axisLabel(for: timeframe),
                readoutLabel: ScoreDateFormatters.readoutLabel(
                    for: point.date,
                    timeframe: timeframe,
                    showsWeekday: timeframe == .week
                ),
                value: point.value
            )
        }
    }
}

extension Array where Element == MetricBarPoint {
    typealias Selection = KeyPath<[MetricBarPoint], MetricBarPoint?>

    var latest: MetricBarPoint? {
        last { $0.value != nil }
    }

    var latestActive: MetricBarPoint? {
        last { ($0.value ?? 0) > 0 }
    }

    var highest: MetricBarPoint? {
        self.max { ($0.value ?? 0) < ($1.value ?? 0) }
    }

    var total: Double {
        reduce(0) { $0 + ($1.value ?? 0) }
    }

    func selected(_ id: String?, default fallback: Selection) -> MetricBarPoint? {
        first { $0.id == id } ?? self[keyPath: fallback]
    }
}

struct MetricBarGoal {
    let value: Double
    let tolerance: Double
    var rule = ChartGridRule()

    func isCrowded(at maximum: Double) -> Bool {
        abs(maximum - value) < max(tolerance, maximum * 0.12)
    }
}

struct MetricBarStyle {
    let yAxisWidth: CGFloat
    let barWidth: ClosedRange<CGFloat>
    var emptyBarHeight: CGFloat = 0
    var goal: MetricBarGoal?
    let color: (_ value: Double, _ isMarked: Bool) -> Color
    var highlightsMarkedBar = false
    var groupsAxisWithGrid = false
    let defaultReadout: [MetricBarPoint].Selection
    var defaultMarker: [MetricBarPoint].Selection?
    let text: (Double?) -> String
    let tickText: (Double) -> String

    func maximum(for points: [MetricBarPoint]) -> Double {
        let highest = max(points.compactMap(\.value).max() ?? 0, goal?.value ?? 0, 100)
        guard let goal, goal.isCrowded(at: highest) else { return highest }
        return highest * 1.18
    }

    func ticks(maximum: Double) -> [Double] {
        guard let goal else { return [maximum, maximum / 2, 0] }
        return goal.isCrowded(at: maximum) ? [maximum, 0] : [maximum, goal.value, 0]
    }

    func rule(for tick: Double) -> ChartGridRule? {
        guard tick > 0 else { return nil }
        guard let goal, tick == goal.value else { return ChartGridRule() }
        return goal.rule
    }
}

struct MetricBarChart: View {
    let points: [MetricBarPoint]
    let timeframe: ScoreTimeframe
    let style: MetricBarStyle
    @Binding var selectedID: String?

    var body: some View {
        let marked = style.defaultMarker.flatMap { points.selected(selectedID, default: $0) }

        InspectableChart(yAxisWidth: style.yAxisWidth) { x, plotWidth in
            selectedID = SharedChartGeometry
                .nearestBucketIndex(to: x, width: plotWidth, count: points.count)
                .map { points[$0].id }
        } content: { plot in
            MetricBars(
                points: points,
                timeframe: timeframe,
                style: style,
                plot: plot,
                markedID: style.highlightsMarkedBar ? marked?.id : nil
            )

            if let marked, let index = points.firstIndex(where: { $0.id == marked.id }) {
                ChartSelectionRule(
                    x: SharedChartGeometry.bucketCenter(
                        index: index,
                        count: points.count,
                        in: plot
                    ),
                    plot: plot
                )
            }
        }
    }
}

private struct MetricBars: View {
    let points: [MetricBarPoint]
    let timeframe: ScoreTimeframe
    let style: MetricBarStyle
    let plot: CGRect
    let markedID: String?

    var body: some View {
        let maximum = style.maximum(for: points)
        let step = plot.width / CGFloat(max(points.count, 1))
        let widestBar = timeframe == .year ? 18 : style.barWidth.upperBound
        let barWidth = max(style.barWidth.lowerBound, min(widestBar, step * 0.62))

        ZStack(alignment: .topLeading) {
            if style.groupsAxisWithGrid {
                ZStack(alignment: .topLeading) {
                    MetricBarGrid(style: style, plot: plot, maximum: maximum)
                    MetricBarAxis(points: points, timeframe: timeframe, plot: plot)
                }
            } else {
                MetricBarGrid(style: style, plot: plot, maximum: maximum)
            }

            ForEach(Array(points.enumerated()), id: \.element.id) { index, point in
                let value = point.value ?? 0
                let height = max(
                    value > 0 ? 3 : style.emptyBarHeight,
                    CGFloat(value / maximum) * plot.height
                )
                MetricBar(
                    point: point,
                    color: style.color(value, point.id == markedID),
                    size: CGSize(width: barWidth, height: height),
                    position: CGPoint(
                        x: SharedChartGeometry.bucketCenter(
                            index: index,
                            count: points.count,
                            in: plot
                        ),
                        y: plot.maxY - height / 2
                    ),
                    text: style.text
                )
            }

            if !style.groupsAxisWithGrid {
                MetricBarAxis(points: points, timeframe: timeframe, plot: plot)
            }
        }
    }
}

private struct MetricBar: View {
    let point: MetricBarPoint
    let color: Color
    let size: CGSize
    let position: CGPoint
    let text: (Double?) -> String

    var body: some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(color.gradient)
            .frame(width: size.width, height: size.height)
            .position(position)
            .accessibilityLabel("\(point.readoutLabel), \(text(point.value))")
    }
}

private struct MetricBarGrid: View {
    let style: MetricBarStyle
    let plot: CGRect
    let maximum: Double

    var body: some View {
        ForEach(style.ticks(maximum: maximum), id: \.self) { tick in
            ChartGridLine(
                label: style.tickText(tick),
                rule: style.rule(for: tick),
                y: plot.maxY - CGFloat(tick / maximum) * plot.height,
                plot: plot
            )
        }
    }
}

private struct MetricBarAxis: View {
    let points: [MetricBarPoint]
    let timeframe: ScoreTimeframe
    let plot: CGRect

    var body: some View {
        ForEach(visibleIndexes, id: \.self) { index in
            Text(points[index].axisLabel)
                .chartAxisLabel()
                .frame(width: timeframe == .year ? 30 : 36)
                .position(
                    x: SharedChartGeometry.bucketCenter(
                        index: index,
                        count: points.count,
                        in: plot
                    ),
                    y: plot.maxY + 18
                )
        }
    }

    private var visibleIndexes: [Int] {
        timeframe == .day
            ? [0, 6, 12, 18, 23].filter { $0 < points.count }
            : SharedChartGeometry.axisIndexes(count: points.count, timeframe: timeframe)
    }
}
