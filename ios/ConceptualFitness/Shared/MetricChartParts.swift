import SwiftUI

struct InspectableChart<Content: View>: View {
    let yAxisWidth: CGFloat
    let onInspect: (_ x: CGFloat, _ plotWidth: CGFloat) -> Void
    @ViewBuilder let content: (CGRect) -> Content

    var body: some View {
        GeometryReader { proxy in
            let xAxisHeight: CGFloat = 28
            let plot = CGRect(
                x: yAxisWidth,
                y: 8,
                width: max(proxy.size.width - yAxisWidth, 1),
                height: max(proxy.size.height - xAxisHeight - 10, 120)
            )

            ZStack(alignment: .topLeading) {
                content(plot)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        onInspect(value.location.x - plot.minX, plot.width)
                    }
            )
        }
        .chartTextSize()
    }
}

struct ChartGridRule {
    var color: Color = .primary.opacity(0.08)
    var height: CGFloat = 1
}

struct ChartGridLine: View {
    let label: String
    let rule: ChartGridRule?
    let y: CGFloat
    let plot: CGRect

    var body: some View {
        let labelWidth = plot.minX - 6
        Text(label)
            .chartAxisLabel()
            .frame(width: labelWidth, alignment: .trailing)
            .position(x: labelWidth / 2, y: y)
        if let rule {
            Rectangle()
                .fill(rule.color)
                .frame(width: plot.width, height: rule.height)
                .position(x: plot.midX, y: y)
        }
    }
}

struct ChartSelectionRule: View {
    let x: CGFloat
    let plot: CGRect

    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.13))
            .frame(width: 1, height: plot.height)
            .position(x: x, y: plot.midY)
    }
}

struct DashedChartLine<Style: ShapeStyle>: View {
    let start: CGPoint
    let end: CGPoint
    let style: Style
    var lineWidth: CGFloat = 1
    let dash: [CGFloat]

    var body: some View {
        Path { path in
            path.move(to: start)
            path.addLine(to: end)
        }
        .stroke(style, style: StrokeStyle(lineWidth: lineWidth, dash: dash))
    }
}

struct ChartInspectionLine: View {
    let x: CGFloat
    let top: CGFloat
    let height: CGFloat

    var body: some View {
        DashedChartLine(
            start: CGPoint(x: x, y: top),
            end: CGPoint(x: x, y: top + height),
            style: .primary.opacity(0.22),
            dash: [3, 3]
        )
    }
}

struct MetricLineShape: Shape {
    let values: [Double?]
    let bounds: ClosedRange<Double>
    let connectsGaps: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        var hasActiveSegment = false
        for (index, value) in values.enumerated() {
            guard let value else {
                if !connectsGaps {
                    hasActiveSegment = false
                }
                continue
            }
            let coordinate = SharedChartGeometry.location(
                index: index, count: values.count, value: value, bounds: bounds, in: rect
            )
            if hasActiveSegment {
                path.addLine(to: coordinate)
            } else {
                path.move(to: coordinate)
                hasActiveSegment = true
            }
        }
        return path
    }
}

struct MetricBandShape: Shape {
    let lowerValues: [Double?]
    let upperValues: [Double?]
    let bounds: ClosedRange<Double>

    func path(in rect: CGRect) -> Path {
        let edges = zip(lowerValues, upperValues).enumerated().compactMap { index, edge -> (
            lower: CGPoint,
            upper: CGPoint
        )? in
            guard let lower = edge.0, let upper = edge.1 else { return nil }
            let location = { value in
                SharedChartGeometry.location(
                    index: index, count: lowerValues.count, value: value, bounds: bounds, in: rect
                )
            }
            return (location(lower), location(upper))
        }
        guard edges.count >= 2 else { return Path() }

        var path = Path()
        path.addLines(edges.map(\.upper) + edges.reversed().map(\.lower))
        path.closeSubpath()
        return path
    }
}

extension Text {
    func chartAxisLabel() -> some View {
        font(.caption2.weight(.bold))
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }

    func chartEmptyMessage(minHeight: CGFloat) -> some View {
        font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: minHeight)
    }
}

extension View {
    func placed(in plot: CGRect) -> some View {
        frame(width: plot.width, height: plot.height)
            .offset(x: plot.minX, y: plot.minY)
    }
}
