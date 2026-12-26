import SwiftUI

let heartRateZoneNames = ["zone_1", "zone_2", "zone_3", "zone_4"]

func heartRateZoneColor(_ zone: String) -> Color {
    switch zone {
    case "zone_1": return HealthTheme.color(for: .stable)
    case "zone_2": return HealthTheme.color(for: .positive)
    case "zone_3": return HealthTheme.color(for: .strain)
    case "zone_4": return HealthTheme.color(for: .risk)
    default: return .secondary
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
        return heartRateZoneNames.enumerated().map { index, zone in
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
        ChartInspectionLine(x: location.x, top: frame.topPadding, height: frame.plotHeight)

        Circle()
            .fill(heartRateZoneColor(plot.zone(for: point.value)))
            .overlay { Circle().stroke(.white, lineWidth: 2) }
            .frame(width: 12, height: 12)
            .position(location)
    }
}

struct HeartRateZoneBreakdown: View {
    let zones: [WorkoutHeartRateZone]
    let emptyMessage: String
    let title: (WorkoutHeartRateZone) -> String
    let threshold: (WorkoutHeartRateZone) -> String?
    let duration: (Int) -> String
    @Environment(\.dynamicTypeSize) private var typeSize

    private var activeZones: [WorkoutHeartRateZone] {
        zones.filter { $0.seconds > 0 }
    }

    private var totalSeconds: Int {
        zones.reduce(0) { $0 + $1.seconds }
    }

    var body: some View {
        if activeZones.isEmpty {
            Text(emptyMessage)
                .chartEmptyMessage(minHeight: 90)
        } else {
            stackedBar
                .frame(height: 16)

            VStack(spacing: 10) {
                ForEach(zones) { zone in
                    row(for: zone)
                }
            }
        }
    }

    private func share(of zone: WorkoutHeartRateZone) -> Double {
        Double(zone.seconds) / Double(max(1, totalSeconds))
    }

    private var stackedBar: some View {
        GeometryReader { proxy in
            HStack(spacing: 3) {
                ForEach(activeZones) { zone in
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(heartRateZoneColor(zone.zone).gradient)
                        .frame(width: max(4, proxy.size.width * CGFloat(zone.seconds) / CGFloat(max(1, totalSeconds))))
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func row(for zone: WorkoutHeartRateZone) -> some View {
        let stacks = typeSize >= .accessibility3
        return HStack(spacing: 12) {
            Circle()
                .fill(heartRateZoneColor(zone.zone))
                .frame(width: 10, height: 10)

            AdaptiveStack(spacing: 12, largeSpacing: 4, stacksFrom: .accessibility3) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title(zone))
                        .font(.subheadline.weight(.bold))
                        .fixedSize(horizontal: false, vertical: true)
                    if let thresholdText = threshold(zone) {
                        Text(thresholdText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                            .minimumScaleFactor(0.7)
                    }
                }

                Spacer(minLength: stacks ? 0 : nil)

                VStack(alignment: stacks ? .leading : .trailing, spacing: 2) {
                    Text(duration(zone.seconds))
                        .font(.subheadline.weight(.bold))
                        .monospacedDigit()
                    Text("\(Int((share(of: zone) * 100).rounded()))%")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct HeartRatePlotInspector<Value: View>: View {
    let plot: HeartRatePlot
    let lineWidth: CGFloat
    let topPadding: CGFloat
    let bandOpacity: Double
    var separatesBands = false
    var restingPoint: HeartRatePlotPoint?
    @ViewBuilder let value: (HeartRatePlotPoint) -> Value

    @State private var selectedProgress: Double?

    var body: some View {
        let selectedPoint = selectedProgress.flatMap(plot.nearestPoint) ?? restingPoint
        VStack(alignment: .leading, spacing: 12) {
            readout(for: selectedPoint)

            GeometryReader { proxy in
                let frame = HeartRatePlotFrame(size: proxy.size, topPadding: topPadding)

                ZStack(alignment: .topLeading) {
                    HeartRatePlotBands(
                        plot: plot,
                        frame: frame,
                        opacity: bandOpacity,
                        areSeparated: separatesBands
                    )
                    HeartRatePlotLine(plot: plot, frame: frame, lineWidth: lineWidth)
                    if let selectedPoint {
                        HeartRatePlotMarker(point: selectedPoint, plot: plot, frame: frame)
                    }
                    HeartRatePlotAxis(plot: plot, frame: frame)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            selectedProgress = min(1, max(0, drag.location.x / frame.plotWidth))
                        }
                )
            }
            .chartTextSize()
        }
    }

    @ViewBuilder
    private func readout(for selectedPoint: HeartRatePlotPoint?) -> some View {
        if let selectedPoint {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                value(selectedPoint)
                Text(selectedPoint.timeLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        } else {
            Text("Drag across the chart to inspect heart rate.")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct HeartRatePlotBands: View {
    let plot: HeartRatePlot
    let frame: HeartRatePlotFrame
    let opacity: Double
    let areSeparated: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(plot.bands, content: bandView)
        }
    }

    @ViewBuilder
    private func bandView(_ band: HeartRateZoneBand) -> some View {
        let top = frame.y(for: band.upperBound, in: plot.bounds)
        let bottom = frame.y(for: band.lowerBound, in: plot.bounds)
        let height = max(1, bottom - top)
        Rectangle()
            .fill(heartRateZoneColor(band.zone).opacity(opacity))
            .frame(width: frame.plotWidth, height: height)
            .position(x: frame.plotWidth / 2, y: top + height / 2)

        if areSeparated {
            Path { path in
                path.move(to: CGPoint(x: 0, y: top))
                path.addLine(to: CGPoint(x: frame.plotWidth, y: top))
            }
            .stroke(HealthTheme.card, lineWidth: 1)
        }

        Text("Z\(band.zone.suffix(1))")
            .font(.caption2.weight(.bold))
            .foregroundStyle(heartRateZoneColor(band.zone).forText)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .position(x: frame.plotWidth + frame.labelGutter / 2, y: top + height / 2)
    }
}
