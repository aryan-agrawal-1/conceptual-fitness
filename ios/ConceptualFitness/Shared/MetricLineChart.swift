import SwiftUI

struct MetricLineBand {
    let color: Color
    var fillOpacity = 0.14
    var lineOpacity = 0.42
    var lineWidth: CGFloat = 1.4
}

struct MetricLineStyle {
    var yAxisWidth: CGFloat = 38
    let color: Color
    var connectsGaps = false
    var band: MetricLineBand?
    let bounds: ([MetricDisplayPoint]) -> ClosedRange<Double>
    var ticks: (ClosedRange<Double>) -> [Double] = { bounds in
        [bounds.upperBound, (bounds.lowerBound + bounds.upperBound) / 2, bounds.lowerBound]
    }
    let text: (Double) -> String
    var rule: (_ tick: Double) -> ChartGridRule = { _ in ChartGridRule() }
    var shadedBelow: (value: Double, color: Color)?
    var referenceValue: Double?
    var showsDayAxisLabels = true
}

struct MetricLineChart: View {
    let points: [MetricDisplayPoint]
    let selectedPoint: MetricDisplayPoint?
    let timeframe: ScoreTimeframe
    let style: MetricLineStyle
    let markColor: (MetricDisplayPoint) -> Color
    let spokenValue: (Double) -> String
    @Binding var selectedID: String?

    var body: some View {
        let bounds = style.bounds(points)

        InspectableChart(yAxisWidth: style.yAxisWidth) { x, plotWidth in
            selectedID = points.nearestID(to: x, width: plotWidth)
        } content: { plot in
            MetricLineScale(
                points: points,
                timeframe: timeframe,
                style: style,
                plot: plot,
                bounds: bounds
            )

            if let selectedPoint, let index = points.index(of: selectedPoint) {
                let x = SharedChartGeometry.xPosition(index: index, count: points.count, in: plot)
                ChartSelectionRule(x: x, plot: plot)
                if let value = selectedPoint.value {
                    Circle()
                        .fill(HealthTheme.card)
                        .frame(width: 13, height: 13)
                        .overlay(
                            Circle().stroke(markColor(selectedPoint), lineWidth: 3)
                        )
                        .position(
                            x: x,
                            y: SharedChartGeometry.yPosition(value: value, bounds: bounds, in: plot)
                        )
                }
            }

            if timeframe == .week {
                ForEach(Array(points.enumerated()), id: \.element.id) { index, point in
                    if let value = point.value {
                        let diameter: CGFloat = point.id == selectedPoint?.id ? 9 : 6
                        Circle()
                            .fill(markColor(point))
                            .frame(width: diameter, height: diameter)
                            .position(SharedChartGeometry.location(
                                index: index,
                                count: points.count,
                                value: value,
                                bounds: bounds,
                                in: plot
                            ))
                            .accessibilityLabel(
                                "\(point.readoutLabel(for: timeframe)), \(spokenValue(value))"
                            )
                    }
                }
            }
        }
    }
}

struct MetricLineScale: View {
    let points: [MetricDisplayPoint]
    let timeframe: ScoreTimeframe
    let style: MetricLineStyle
    let plot: CGRect
    let bounds: ClosedRange<Double>

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let shading = style.shadedBelow, bounds.lowerBound < shading.value {
                let height = max(plot.maxY - y(for: shading.value), 0)
                Rectangle()
                    .fill(shading.color)
                    .frame(width: plot.width, height: height)
                    .position(x: plot.midX, y: y(for: shading.value) + height / 2)
            }

            ForEach(style.ticks(bounds), id: \.self) { tick in
                ChartGridLine(
                    label: style.text(tick),
                    rule: style.rule(tick),
                    y: y(for: tick),
                    plot: plot
                )
            }

            if let referenceValue = style.referenceValue, bounds.contains(referenceValue) {
                Rectangle()
                    .fill(Color.primary.opacity(0.16))
                    .frame(width: plot.width, height: 1.2)
                    .position(x: plot.midX, y: y(for: referenceValue))
            }

            if let band = style.band {
                MetricBandShape(
                    lowerValues: points.map(\.baselineLowerBound),
                    upperValues: points.map(\.baselineUpperBound),
                    bounds: bounds
                )
                .fill(band.color.opacity(band.fillOpacity))
                .placed(in: plot)

                MetricLineShape(
                    values: points.map(\.baselineValue),
                    bounds: bounds,
                    connectsGaps: true
                )
                    .stroke(
                        band.color.opacity(band.lineOpacity),
                        style: StrokeStyle(lineWidth: band.lineWidth, dash: [5, 5])
                    )
                    .placed(in: plot)
            }

            MetricLineShape(
                values: points.map(\.value),
                bounds: bounds,
                connectsGaps: style.connectsGaps
            )
                .stroke(
                    style.color.gradient,
                    style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round)
                )
                .placed(in: plot)

            ForEach(axisIndexes, id: \.self) { index in
                Text(points[index].axisLabel(for: timeframe))
                    .chartAxisLabel()
                    .frame(width: timeframe == .year ? 30 : 34)
                    .position(
                        x: SharedChartGeometry.xPosition(
                            index: index,
                            count: points.count,
                            in: plot
                        ),
                        y: plot.maxY + 18
                    )
            }
        }
    }

    private var axisIndexes: [Int] {
        guard timeframe != .day || style.showsDayAxisLabels else { return [] }
        return SharedChartGeometry.axisIndexes(count: points.count, timeframe: timeframe)
    }

    private func y(for value: Double) -> CGFloat {
        SharedChartGeometry.yPosition(value: value, bounds: bounds, in: plot)
    }
}

struct MetricLinePanel<Chart: View, EmptyState: View>: View {
    let title: String
    let points: [MetricDisplayPoint]
    let timeframe: ScoreTimeframe
    let unit: String
    let text: (Double) -> String
    let status: (MetricDisplayPoint) -> MetricStatus
    @ViewBuilder let chart: (
        _ selectedPoint: MetricDisplayPoint?,
        _ selectedID: Binding<String?>
    ) -> Chart
    @ViewBuilder let emptyState: EmptyState
    @State private var selectedID: String?

    private var selectedPoint: MetricDisplayPoint? {
        points.first { $0.id == selectedID } ?? points.latest
    }

    var body: some View {
        DetailSection(title: title, systemImage: "chart.xyaxis.line") {
            if points.latest == nil {
                emptyState
            } else {
                let selectedPoint = self.selectedPoint
                chart(selectedPoint, $selectedID)
                    .frame(height: 236)

                if let selectedPoint {
                    let status = status(selectedPoint)
                    ChartReadout(
                        title: selectedPoint.readoutLabel(for: timeframe),
                        subtitle: status.title,
                        subtitleTint: status.color,
                        value: selectedPoint.value.map(text) ?? "--",
                        unit: unit
                    )
                    .padding(.top, 2)
                }
            }
        }
    }
}

extension Array where Element == MetricDisplayPoint {
    func index(of point: MetricDisplayPoint) -> Int? {
        firstIndex { $0.id == point.id }
    }

    func nearestID(to x: CGFloat, width: CGFloat) -> String? {
        SharedChartGeometry.nearestIndex(to: x, width: width, count: count).map { self[$0].id }
    }
}
