import SwiftUI

enum MiniMetricChartKind {
    case baselineLine
    case thresholdLine
    case bars
    case rangeLine
    case intradayLine
    case sleepStages
    case empty
}

struct MiniMetricChartPoint: Decodable {
    let date: String?
    let bucketStart: String?
    let observedAt: String?
    let value: Double?
    let unit: String?
    let dataQuality: String?
    let minValue: Double?
    let maxValue: Double?
    let baselineValue: Double?
    let baselineLowerBound: Double?
    let baselineUpperBound: Double?
    let comparison: String?
    let stage: String?
    let startClock: String?
    let endClock: String?
    let offsetStartMinutes: Double?
    let offsetEndMinutes: Double?
    let durationMinutes: Double?

    enum CodingKeys: String, CodingKey {
        case date
        case bucketStart = "bucket_start"
        case observedAt = "observed_at"
        case value
        case unit
        case dataQuality = "data_quality"
        case minValue = "min_value"
        case maxValue = "max_value"
        case baselineValue = "baseline_value"
        case baselineLowerBound = "baseline_lower_bound"
        case baselineUpperBound = "baseline_upper_bound"
        case comparison
        case stage
        case startClock = "start_clock"
        case endClock = "end_clock"
        case offsetStartMinutes = "offset_start_minutes"
        case offsetEndMinutes = "offset_end_minutes"
        case durationMinutes = "duration_minutes"
    }
}

struct WeekMetricChart: View {
    let points: [MiniMetricChartPoint]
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
    let points: [MiniMetricChartPoint]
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
    let points: [MiniMetricChartPoint]
    let tint: Color

    var body: some View {
        GeometryReader { proxy in
            let rect = CGRect(origin: .zero, size: proxy.size).insetBy(dx: 4, dy: 0)
            let bounds = valueBounds

            ZStack {
                baselineBand(in: rect, bounds: bounds)?
                    .fill(tint.opacity(0.14))

                line(in: rect, bounds: bounds, value: \.baselineValue)
                    .stroke(tint.opacity(0.30), style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))

                line(in: rect, bounds: bounds, value: \.value)
                    .stroke(tint, style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))

                let positions = points.indices.compactMap { position(of: $0, value: \.value, in: rect, bounds: bounds) }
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

    private func position(
        of index: Int,
        value: KeyPath<MiniMetricChartPoint, Double?>,
        in rect: CGRect,
        bounds: ClosedRange<Double>
    ) -> CGPoint? {
        guard let value = points[index][keyPath: value] else { return nil }
        let span = max(bounds.upperBound - bounds.lowerBound, 0.001)
        let progress = (value - bounds.lowerBound) / span
        return CGPoint(
            x: rect.minX + CGFloat(index) / CGFloat(max(points.count - 1, 1)) * rect.width,
            y: rect.maxY - CGFloat(progress) * rect.height
        )
    }

    private func line(
        in rect: CGRect,
        bounds: ClosedRange<Double>,
        value: KeyPath<MiniMetricChartPoint, Double?>
    ) -> Path {
        var path = Path()
        var isConnected = false
        for index in points.indices {
            let position = position(of: index, value: value, in: rect, bounds: bounds)
            if let position, isConnected {
                path.addLine(to: position)
            } else if let position {
                path.move(to: position)
            }
            isConnected = position != nil
        }
        return path
    }

    private func baselineBand(in rect: CGRect, bounds: ClosedRange<Double>) -> Path? {
        let indexes = points.indices.filter { points[$0].baselineLowerBound != nil && points[$0].baselineUpperBound != nil }
        guard indexes.count >= 2 else { return nil }
        let upper = indexes.compactMap { position(of: $0, value: \.baselineUpperBound, in: rect, bounds: bounds) }
        let lower = indexes.compactMap { position(of: $0, value: \.baselineLowerBound, in: rect, bounds: bounds) }
        var path = Path()
        path.addLines(upper + lower.reversed())
        path.closeSubpath()
        return path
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
