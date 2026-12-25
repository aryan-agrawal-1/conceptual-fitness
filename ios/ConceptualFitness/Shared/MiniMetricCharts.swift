import SwiftUI

struct WeekMetricChart: View {
    let points: [BaselineMetricChartPoint]
    let drawsBars: Bool
    let tint: Color

    var body: some View {
        Group {
            if points.compactMap(\.value).isEmpty {
                MiniEmptyChart(tint: tint)
            } else if drawsBars {
                WeekBarChart(points: points, tint: tint)
            } else {
                WeekLineChart(points: points, tint: tint)
            }
        }
        .frame(minHeight: 42, maxHeight: .infinity)
        .accessibilityHidden(true)
    }
}

private struct WeekBarChart: View {
    let points: [BaselineMetricChartPoint]
    let tint: Color

    var body: some View {
        GeometryReader { proxy in
            let peak = max(points.compactMap(\.value).max() ?? 1, 1)
            HStack(alignment: .bottom, spacing: 5) {
                ForEach(Array(points.enumerated()), id: \.offset) { index, point in
                    Capsule()
                        .fill(tint.opacity(fillOpacity(index: index, value: point.value)))
                        .frame(height: max(5, CGFloat((point.value ?? 0) / peak) * proxy.size.height))
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }

    private func fillOpacity(index: Int, value: Double?) -> Double {
        if value == nil { return 0.14 }
        return index == points.count - 1 ? 1 : 0.42
    }
}

private struct WeekLineChart: View {
    let points: [BaselineMetricChartPoint]
    let tint: Color

    var body: some View {
        GeometryReader { proxy in
            let rect = CGRect(origin: .zero, size: proxy.size).insetBy(dx: 4, dy: 0)
            let bounds = valueBounds

            ZStack(alignment: .topLeading) {
                MetricBandShape(
                    lowerValues: points.map(\.baselineLowerBound),
                    upperValues: points.map(\.baselineUpperBound),
                    bounds: bounds
                )
                .fill(tint.opacity(0.14))
                .placed(in: rect)

                MetricLineShape(values: points.map(\.baselineValue), bounds: bounds, connectsGaps: false)
                    .stroke(tint.opacity(0.30), style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
                    .placed(in: rect)

                MetricLineShape(values: points.map(\.value), bounds: bounds, connectsGaps: false)
                    .stroke(tint, style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
                    .placed(in: rect)

                let positions = points.enumerated().compactMap { index, point in
                    point.value.map {
                        SharedChartGeometry.location(index: index, count: points.count, value: $0, bounds: bounds, in: rect)
                    }
                }
                ForEach(Array(positions.enumerated()), id: \.offset) { index, position in
                    let size: CGFloat = index == positions.count - 1 ? 8 : 5
                    Circle()
                        .fill(tint)
                        .frame(width: size, height: size)
                        .position(position)
                }
            }
        }
    }

    private var valueBounds: ClosedRange<Double> {
        let values = points.flatMap { point in
            [point.value, point.baselineValue, point.baselineLowerBound, point.baselineUpperBound].compactMap(\.self)
        }
        guard let minValue = values.min(), let maxValue = values.max() else { return 0...1 }
        let span = max(maxValue - minValue, 1)
        return (minValue - span * 0.18)...(maxValue + span * 0.18)
    }
}

private struct MiniEmptyChart: View {
    let tint: Color

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<7, id: \.self) { index in
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(tint.opacity(0.10 + Double(index % 3) * 0.035))
                    .frame(height: CGFloat(12 + (index % 3) * 7))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }
}
