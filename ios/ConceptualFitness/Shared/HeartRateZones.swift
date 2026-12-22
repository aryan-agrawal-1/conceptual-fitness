import SwiftUI

func heartRateZoneColor(_ zone: String) -> Color {
    switch zone {
    case "zone_1": return HealthTheme.color(for: .stable)
    case "zone_2": return HealthTheme.color(for: .positive)
    case "zone_3": return HealthTheme.color(for: .strain)
    case "zone_4": return HealthTheme.color(for: .risk)
    default: return .secondary
    }
}

func heartRateZoneShortLabel(_ zone: String) -> String {
    switch zone {
    case "zone_1": return "Z1"
    case "zone_2": return "Z2"
    case "zone_3": return "Z3"
    case "zone_4": return "Z4"
    default: return zone.displayTitle
    }
}

struct HeartRatePlotPoint {
    let index: Int
    let date: Date?
    let value: Double
    let progress: Double

    var timeLabel: String {
        date.map(DashboardFormatters.workoutTime.string) ?? "\(index + 1)"
    }
}

struct HeartRateZoneBand: Identifiable {
    let zone: String
    let lowerBound: Double
    let upperBound: Double

    var id: String { zone }

    static func equalBands(in bounds: ClosedRange<Double>) -> [HeartRateZoneBand] {
        let span = max(1, bounds.upperBound - bounds.lowerBound)
        return ["zone_1", "zone_2", "zone_3", "zone_4"].enumerated().map { index, zone in
            HeartRateZoneBand(
                zone: zone,
                lowerBound: bounds.lowerBound + span * Double(index) / 4,
                upperBound: bounds.lowerBound + span * Double(index + 1) / 4
            )
        }
    }
}

struct HeartRateZoneRun {
    let zone: String
    var pointIndexes: ClosedRange<Int>
}

final class HeartRatePlot {
    let points: [HeartRatePlotPoint]
    let bounds: ClosedRange<Double>
    let bands: [HeartRateZoneBand]
    let runs: [HeartRateZoneRun]

    init(points: [HeartRatePlotPoint], bounds: ClosedRange<Double>, bands: [HeartRateZoneBand]) {
        self.points = points
        self.bounds = bounds
        self.bands = bands
        runs = Self.runs(points: points, bands: bands)
    }

    func nearestPoint(to progress: Double) -> HeartRatePlotPoint? {
        points.min { abs($0.progress - progress) < abs($1.progress - progress) }
    }

    func zone(for value: Double) -> String {
        Self.zone(for: value, in: bands)
    }

    private static func zone(for value: Double, in bands: [HeartRateZoneBand]) -> String {
        bands.first { value >= $0.lowerBound && value <= $0.upperBound }?.zone
            ?? bands.last?.zone
            ?? "zone_1"
    }

    private static func runs(points: [HeartRatePlotPoint], bands: [HeartRateZoneBand]) -> [HeartRateZoneRun] {
        var runs: [HeartRateZoneRun] = []
        for index in points.indices.dropFirst() {
            let zone = zone(for: (points[index - 1].value + points[index].value) / 2, in: bands)
            if let last = runs.last, last.zone == zone {
                runs[runs.count - 1].pointIndexes = last.pointIndexes.lowerBound...index
            } else {
                runs.append(HeartRateZoneRun(zone: zone, pointIndexes: (index - 1)...index))
            }
        }
        return runs
    }
}

struct HeartRatePlotFrame {
    let plotWidth: CGFloat
    let plotHeight: CGFloat
    let labelGutter: CGFloat
    let topPadding: CGFloat

    init(size: CGSize, topPadding: CGFloat) {
        labelGutter = 34
        plotWidth = max(1, size.width - labelGutter)
        plotHeight = max(1, size.height - topPadding - 28)
        self.topPadding = topPadding
    }

    func y(for value: Double, in bounds: ClosedRange<Double>) -> CGFloat {
        topPadding + plotHeight - plotHeight * CGFloat((value - bounds.lowerBound) / max(1, bounds.upperBound - bounds.lowerBound))
    }

    func location(of point: HeartRatePlotPoint, in bounds: ClosedRange<Double>) -> CGPoint {
        CGPoint(x: plotWidth * CGFloat(point.progress), y: y(for: point.value, in: bounds))
    }
}

struct HeartRatePlotLine: View {
    let plot: HeartRatePlot
    let frame: HeartRatePlotFrame
    let lineWidth: CGFloat

    var body: some View {
        Canvas { context, _ in
            context.translateBy(x: lineWidth, y: lineWidth)
            let style = StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
            for run in plot.runs {
                var path = Path()
                path.addLines(plot.points[run.pointIndexes].map { frame.location(of: $0, in: plot.bounds) })
                context.stroke(path, with: .color(heartRateZoneColor(run.zone)), style: style)
            }
        }
        .padding(-lineWidth)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct HeartRatePlotAxis: View {
    let plot: HeartRatePlot
    let frame: HeartRatePlotFrame

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let first = plot.points.first {
                label(first.timeLabel, x: 0)
            }
            if let last = plot.points.last {
                label(last.timeLabel, x: frame.plotWidth)
            }
        }
    }

    private func label(_ title: String, x: CGFloat) -> some View {
        Text(title)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.secondary)
            .position(x: x, y: frame.topPadding + frame.plotHeight + 18)
    }
}

struct HeartRatePlotMarker: View {
    let point: HeartRatePlotPoint
    let plot: HeartRatePlot
    let frame: HeartRatePlotFrame

    var body: some View {
        let location = frame.location(of: point, in: plot.bounds)
        Path { path in
            path.move(to: CGPoint(x: location.x, y: frame.topPadding))
            path.addLine(to: CGPoint(x: location.x, y: frame.topPadding + frame.plotHeight))
        }
        .stroke(.primary.opacity(0.22), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

        Circle()
            .fill(heartRateZoneColor(plot.zone(for: point.value)))
            .overlay { Circle().stroke(.white, lineWidth: 2) }
            .frame(width: 12, height: 12)
            .position(location)
    }
}
