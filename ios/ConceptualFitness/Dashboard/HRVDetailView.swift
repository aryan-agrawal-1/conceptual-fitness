import SwiftUI

struct HRVDetailView: View {
    let client: DashboardAPIClient

    var body: some View {
        MetricDetailScreen(
            title: "HRV",
            metricName: "HRV",
            timeframeAccessibilityLabel: "HRV timeframe",
            timeframes: [.week, .month, .year],
            initialTimeframe: .week,
            backendBaseURL: client.baseURL,
            cached: { date, timeframe in
                client.cachedDetail(.heartRateVariability, date: date, timeframe: timeframe)
            },
            load: { date, timeframe in
                try await client.loadHRVDetail(date: date, timeframe: timeframe)
            },
            prepare: { detail, timeframe in
                HRVDisplayPoint.points(from: detail.chart.points, timeframe: timeframe)
            }
        ) { detail, displayPoints, timeframe in
            VStack(alignment: .leading, spacing: 18) {
                HRVSummaryPanel(detail: detail, timeframe: timeframe)
                HRVChartPanel(displayPoints: displayPoints, timeframe: timeframe)
                HRVExplanationPanel()
                HRVPatternPanel(displayPoints: displayPoints, timeframe: timeframe)
            }
        }
    }
}

private struct HRVSummaryPanel: View {
    let detail: HRVDetail
    let timeframe: ScoreTimeframe

    var body: some View {
        MetricHeroPanel(
            eyebrow: "Your recovery",
            headline: recoveryHeadline,
            value: hrvWholeText(detail.summary.primaryValue),
            unit: "ms",
            caption: timeframe == .year ? "monthly avg" : "period avg",
            accent: HealthTheme.hrv,
            stats: [
                MetricHeroStat(title: "Baseline", value: baselineRangeText(detail.summary) ?? "--", tint: HealthTheme.hrv),
                MetricHeroStat(title: "Trend", value: metricHeroTrendText(detail.summary.trend), tint: trendColor(detail.summary.trend)),
                MetricHeroStat(title: timeframe == .week ? "Vs. last week" : "Change", value: changeText, tint: relationColor(detail.summary.baselineRelation))
            ],
            accessibilityLabel: "Average HRV \(hrvWholeText(detail.summary.primaryValue) ?? "no value") milliseconds"
        )
    }

    private var recoveryHeadline: String {
        switch detail.summary.baselineRelation {
        case "below":
            return "Needs care"
        case "above":
            return "Above baseline"
        case "normal":
            return "Recovering well"
        default:
            return "Building baseline"
        }
    }

    private var changeText: String {
        metricHeroSignedChangeText(detail.summary.absoluteChange, unit: "ms")
    }
}

private struct HRVChartPanel: View {
    let displayPoints: [HRVDisplayPoint]
    let timeframe: ScoreTimeframe
    @State private var selectedID: String?

    private var selectedPoint: HRVDisplayPoint? {
        if let selectedID, let point = displayPoints.first(where: { $0.id == selectedID }) {
            return point
        }
        return displayPoints.last(where: { $0.value != nil })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(chartTitle, systemImage: "chart.xyaxis.line")
                .font(.headline)

            if displayPoints.contains(where: { $0.value != nil }) {
                HRVBaselineChart(points: displayPoints, timeframe: timeframe, selectedID: $selectedID)
                    .frame(height: 236)

                if let selectedPoint {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(selectedPoint.readoutLabel(for: timeframe))
                                .font(.subheadline.weight(.bold))
                            Text(relationTitle(selectedPoint.comparison))
                                .font(.caption.weight(.bold))
                                .foregroundStyle(relationColor(selectedPoint.comparison))
                        }
                        Spacer()
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(selectedPoint.value?.clean ?? "--")
                                .font(.title3.weight(.bold))
                                .monospacedDigit()
                            Text("ms")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, 2)
                }
            } else {
                Text("No HRV data was detected for this timeframe.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 160, alignment: .center)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelSurface(cornerRadius: 20)
    }

    private var chartTitle: String {
        switch timeframe {
        case .week: return "Nightly HRV"
        case .month: return "Daily HRV"
        case .year: return "Monthly HRV"
        case .day: return "HRV"
        }
    }
}

private struct HRVBaselineChart: View {
    let points: [HRVDisplayPoint]
    let timeframe: ScoreTimeframe
    @Binding var selectedID: String?

    private var valueBounds: ClosedRange<Double> {
        let values = points.flatMap { point -> [Double] in
            [point.value, point.baselineLowerBound, point.baselineUpperBound].compactMap { $0 }
        }
        guard let minValue = values.min(), let maxValue = values.max() else { return 0...1 }
        let span = max(maxValue - minValue, 8)
        let padding = span * 0.18
        return ((minValue - padding)...(maxValue + padding)).roundedOutward(to: 5)
    }

    private var selectedPoint: HRVDisplayPoint? {
        if let selectedID, let point = points.first(where: { $0.id == selectedID }) {
            return point
        }
        return points.last(where: { $0.value != nil })
    }

    var body: some View {
        GeometryReader { proxy in
            let yAxisWidth: CGFloat = 38
            let xAxisHeight: CGFloat = 28
            let plot = CGRect(
                x: yAxisWidth,
                y: 8,
                width: max(proxy.size.width - yAxisWidth, 1),
                height: max(proxy.size.height - xAxisHeight - 10, 120)
            )
            let bounds = valueBounds
            let selectedPoint = self.selectedPoint

            ZStack(alignment: .topLeading) {
                HRVChartScale(points: points, timeframe: timeframe, plot: plot, bounds: bounds)

                if let selectedPoint, let selectedIndex = points.firstIndex(where: { $0.id == selectedPoint.id }) {
                    let x = xPosition(index: selectedIndex, count: points.count, width: plot.width) + plot.minX
                    Rectangle()
                        .fill(Color.primary.opacity(0.13))
                        .frame(width: 1, height: plot.height)
                        .position(x: x, y: plot.midY)
                    if let value = selectedPoint.value {
                        Circle()
                            .fill(HealthTheme.card)
                            .frame(width: 13, height: 13)
                            .overlay(
                                Circle().stroke(HealthTheme.color(for: .recovery), lineWidth: 3)
                            )
                            .position(x: x, y: yPosition(value: value, bounds: bounds, height: plot.height) + plot.minY)
                    }
                }

                if timeframe == .week {
                    ForEach(Array(points.enumerated()), id: \.element.id) { index, point in
                        if let value = point.value {
                            Circle()
                                .fill(HealthTheme.color(for: .recovery))
                                .frame(width: point.id == selectedPoint?.id ? 9 : 6, height: point.id == selectedPoint?.id ? 9 : 6)
                                .position(
                                    x: xPosition(index: index, count: points.count, width: plot.width) + plot.minX,
                                    y: yPosition(value: value, bounds: bounds, height: plot.height) + plot.minY
                                )
                                .accessibilityLabel("\(point.readoutLabel(for: timeframe)), HRV \(value.clean) milliseconds")
                        }
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        selectedID = nearestPointID(to: value.location.x - plot.minX, width: plot.width)
                    }
            )
        }
    }

    private func nearestPointID(to x: CGFloat, width: CGFloat) -> String? {
        guard let index = SharedChartGeometry.nearestIndex(to: x, width: width, count: points.count) else {
            return nil
        }
        return points[index].id
    }
}

private struct HRVChartScale: View {
    let points: [HRVDisplayPoint]
    let timeframe: ScoreTimeframe
    let plot: CGRect
    let bounds: ClosedRange<Double>

    private var yAxisWidth: CGFloat { plot.minX }

    private var tickValues: [Double] {
        [bounds.upperBound, (bounds.lowerBound + bounds.upperBound) / 2, bounds.lowerBound]
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(tickValues, id: \.self) { tick in
                let y = yPosition(value: tick, bounds: bounds, height: plot.height) + plot.minY
                Text(tick.clean)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(width: yAxisWidth - 6, alignment: .trailing)
                    .position(x: (yAxisWidth - 6) / 2, y: y)
                Rectangle()
                    .fill(Color.primary.opacity(0.08))
                    .frame(width: plot.width, height: 1)
                    .position(x: plot.midX, y: y)
            }

            HRVBaselineBandShape(points: points, bounds: bounds)
                .fill(HealthTheme.color(for: .recovery).opacity(0.14))
                .frame(width: plot.width, height: plot.height)
                .offset(x: plot.minX, y: plot.minY)

            HRVLineShape(points: points, bounds: bounds, valueKind: .baseline, connectsGaps: true)
                .stroke(HealthTheme.color(for: .recovery).opacity(0.42), style: StrokeStyle(lineWidth: 1.4, dash: [5, 5]))
                .frame(width: plot.width, height: plot.height)
                .offset(x: plot.minX, y: plot.minY)

            HRVLineShape(points: points, bounds: bounds, valueKind: .hrv, connectsGaps: false)
                .stroke(HealthTheme.color(for: .recovery).gradient, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                .frame(width: plot.width, height: plot.height)
                .offset(x: plot.minX, y: plot.minY)

            ForEach(xTickItems) { item in
                Text(item.label)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(width: item.width)
                    .position(
                        x: xPosition(index: item.index, count: points.count, width: plot.width) + plot.minX,
                        y: plot.maxY + 18
                    )
            }
        }
    }

    private var xTickItems: [HRVXTick] {
        guard !points.isEmpty else { return [] }
        switch timeframe {
        case .week:
            return points.enumerated().map { index, point in
                HRVXTick(index: index, label: point.axisLabel(for: timeframe), width: 34)
            }
        case .month:
            return SharedChartGeometry.evenlySpacedIndexes(count: points.count, maxCount: 5).map { index in
                HRVXTick(index: index, label: points[index].axisLabel(for: timeframe), width: 34)
            }
        case .year:
            return points.enumerated().map { index, point in
                HRVXTick(index: index, label: point.axisLabel(for: timeframe), width: 30)
            }
        case .day:
            return points.enumerated().map { index, point in
                HRVXTick(index: index, label: point.axisLabel(for: timeframe), width: 34)
            }
        }
    }
}

private struct HRVXTick: Identifiable {
    let index: Int
    let label: String
    let width: CGFloat

    var id: String { "\(index)-\(label)" }
}

private struct HRVExplanationPanel: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("What HRV Means", systemImage: "waveform.path.ecg")
                .font(.headline)
            Text("HRV reflects variation between heartbeats and is often a useful recovery signal.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("Higher-than-usual HRV can suggest good recovery, while sustained drops can show up with stress, illness, poor sleep, alcohol, or heavy training.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelSurface(cornerRadius: 20)
    }
}

private struct HRVPatternPanel: View {
    let displayPoints: [HRVDisplayPoint]
    let timeframe: ScoreTimeframe

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(patternTitle, systemImage: "square.grid.3x3")
                .font(.headline)

            if displayPoints.isEmpty {
                Text("No HRV data was detected for this timeframe.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                patternDots
                HRVLegend()
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelSurface(cornerRadius: 20)
    }

    private var patternTitle: String {
        switch timeframe {
        case .week: return "Week Pattern"
        case .month: return "Month Pattern"
        case .year: return "Year Pattern"
        case .day: return "Pattern"
        }
    }

    @ViewBuilder
    private var patternDots: some View {
        switch timeframe {
        case .week:
            HStack(spacing: 9) {
                ForEach(displayPoints) { point in
                    HRVPatternDot(point: point, timeframe: timeframe)
                        .frame(maxWidth: .infinity)
                }
            }
        case .month:
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 7), spacing: 10) {
                ForEach(displayPoints) { point in
                    HRVPatternDot(point: point, timeframe: timeframe)
                }
            }
        case .year:
            HStack(spacing: 8) {
                ForEach(displayPoints) { point in
                    HRVPatternDot(point: point, timeframe: timeframe)
                        .frame(maxWidth: .infinity)
                }
            }
        case .day:
            HStack(spacing: 9) {
                ForEach(displayPoints) { point in
                    HRVPatternDot(point: point, timeframe: timeframe)
                }
            }
        }
    }
}

private typealias HRVMetricRow = MetricSummaryRow

private struct HRVTrendRow: View {
    let trend: String?

    var body: some View {
        HStack {
            Text("Trend")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.78)
                .layoutPriority(1)
            Spacer()
            HStack(spacing: 5) {
                Image(systemName: trendIcon)
                    .font(.caption.weight(.bold))
                Text(trendTitle)
                    .font(.subheadline.weight(.bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }
            .foregroundStyle(trendColor(trend))
        }
    }

    private var trendTitle: String {
        switch trend {
        case "up": return "Up"
        case "down": return "Down"
        case "flat": return "Steady"
        default: return "No prior data"
        }
    }

    private var trendIcon: String {
        switch trend {
        case "up": return "chart.line.uptrend.xyaxis"
        case "down": return "chart.line.downtrend.xyaxis"
        case "flat": return "minus"
        default: return "questionmark"
        }
    }
}

private struct HRVPatternDot: View {
    let point: HRVDisplayPoint
    let timeframe: ScoreTimeframe

    var body: some View {
        VStack(spacing: 7) {
            Circle()
                .fill(patternColor(for: point))
                .frame(width: 13, height: 13)
            Text(point.axisLabel(for: timeframe))
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .accessibilityLabel("\(point.readoutLabel(for: timeframe)), \(point.value == nil ? "Missing" : relationTitle(point.comparison))")
    }

    private func patternColor(for point: HRVDisplayPoint) -> Color {
        point.value == nil ? missingColor : relationColor(point.comparison)
    }
}

private struct HRVLegend: View {
    private let items: [(String, Color)] = [
        ("Within", HealthTheme.color(for: .recovery)),
        ("Below", HealthTheme.color(for: .caution)),
        ("Above", HealthTheme.color(for: .stable)),
        ("Missing", missingColor)
    ]

    var body: some View {
        HStack(spacing: 12) {
            ForEach(items, id: \.0) { item in
                HStack(spacing: 5) {
                    Circle()
                        .fill(item.1)
                        .frame(width: 8, height: 8)
                    Text(item.0)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct HRVDisplayPoint: Identifiable {
    let id: String
    let date: String
    let value: Double?
    let baselineValue: Double?
    let baselineLowerBound: Double?
    let baselineUpperBound: Double?
    let comparison: String?
    let sampleCount: Int

    func axisLabel(for timeframe: ScoreTimeframe) -> String {
        switch timeframe {
        case .week:
            return ScoreDateFormatters.weekdayLabel(from: date)
        case .month:
            guard let parsedDate = ScoreDateFormatters.date(fromDay: date) else { return date }
            return String(ScoreDateFormatters.calendar.component(.day, from: parsedDate))
        case .year:
            return ScoreDateFormatters.monthLabel(from: date)
        case .day:
            return ScoreDateFormatters.weekdayLabel(from: date)
        }
    }

    func readoutLabel(for timeframe: ScoreTimeframe) -> String {
        if sampleCount > 1 || timeframe == .year {
            return ScoreDateFormatters.monthReadoutLabel(from: date)
        }
        return ScoreDateFormatters.weeklySelectedDateLabel(from: date)
    }

    static func points(from rawPoints: [HRVChartPoint], timeframe: ScoreTimeframe) -> [HRVDisplayPoint] {
        let today = ScoreDateFormatters.apiDate.string(from: Date())
        let elapsedPoints = rawPoints.filter { point in
            guard let date = point.date else { return false }
            return date <= today
        }

        guard timeframe == .year else {
            return elapsedPoints.map {
                HRVDisplayPoint(
                    id: $0.id,
                    date: $0.date ?? "",
                    value: $0.value,
                    baselineValue: $0.baselineValue,
                    baselineLowerBound: $0.baselineLowerBound,
                    baselineUpperBound: $0.baselineUpperBound,
                    comparison: $0.comparison,
                    sampleCount: 1
                )
            }
        }

        let grouped = Dictionary(grouping: elapsedPoints) { point in
            String((point.date ?? "").prefix(7))
        }
        return grouped.keys.sorted().map { key in
            let monthPoints = grouped[key] ?? []
            let values = monthPoints.compactMap(\.value)
            let baselineValues = monthPoints.compactMap(\.baselineValue)
            let lowerBounds = monthPoints.compactMap(\.baselineLowerBound)
            let upperBounds = monthPoints.compactMap(\.baselineUpperBound)
            let averageValue = average(values)
            let lower = average(lowerBounds)
            let upper = average(upperBounds)
            return HRVDisplayPoint(
                id: key,
                date: "\(key)-01",
                value: averageValue,
                baselineValue: average(baselineValues),
                baselineLowerBound: lower,
                baselineUpperBound: upper,
                comparison: comparison(for: averageValue, lower: lower, upper: upper),
                sampleCount: values.count
            )
        }
    }

    private static func average(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    private static func comparison(for value: Double?, lower: Double?, upper: Double?) -> String {
        guard let value, let lower, let upper else { return "unknown" }
        if value < lower { return "below" }
        if value > upper { return "above" }
        return "normal"
    }
}

private struct HRVLineShape: Shape {
    let points: [HRVDisplayPoint]
    let bounds: ClosedRange<Double>
    let valueKind: HRVLineValueKind
    let connectsGaps: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        var hasActiveSegment = false
        for (index, point) in points.enumerated() {
            guard let value = valueKind.value(from: point) else {
                if !connectsGaps {
                    hasActiveSegment = false
                }
                continue
            }
            let coordinate = CGPoint(
                x: xPosition(index: index, count: points.count, width: rect.width),
                y: yPosition(value: value, bounds: bounds, height: rect.height)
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

private enum HRVLineValueKind: Sendable {
    case hrv
    case baseline

    func value(from point: HRVDisplayPoint) -> Double? {
        switch self {
        case .hrv: return point.value
        case .baseline: return point.baselineValue
        }
    }
}

private struct HRVBaselineBandShape: Shape {
    let points: [HRVDisplayPoint]
    let bounds: ClosedRange<Double>

    func path(in rect: CGRect) -> Path {
        let boundedPoints = points.enumerated().filter {
            $0.element.baselineLowerBound != nil && $0.element.baselineUpperBound != nil
        }
        guard boundedPoints.count >= 2 else { return Path() }

        var path = Path()
        for (position, item) in boundedPoints.enumerated() {
            let coordinate = CGPoint(
                x: xPosition(index: item.offset, count: points.count, width: rect.width),
                y: yPosition(value: item.element.baselineUpperBound ?? 0, bounds: bounds, height: rect.height)
            )
            if position == 0 {
                path.move(to: coordinate)
            } else {
                path.addLine(to: coordinate)
            }
        }
        for item in boundedPoints.reversed() {
            path.addLine(to: CGPoint(
                x: xPosition(index: item.offset, count: points.count, width: rect.width),
                y: yPosition(value: item.element.baselineLowerBound ?? 0, bounds: bounds, height: rect.height)
            ))
        }
        path.closeSubpath()
        return path
    }
}

private func xPosition(index: Int, count: Int, width: CGFloat) -> CGFloat {
    SharedChartGeometry.xPosition(index: index, count: count, width: width)
}

private func yPosition(value: Double, bounds: ClosedRange<Double>, height: CGFloat) -> CGFloat {
    let span = max(bounds.upperBound - bounds.lowerBound, 1)
    let ratio = (value - bounds.lowerBound) / span
    return height - (CGFloat(ratio) * height)
}

private func relationTitle(_ relation: String?) -> String {
    switch relation {
    case "normal": return "Within baseline"
    case "below": return "Below baseline"
    case "above": return "Above baseline"
    default: return "No baseline"
    }
}

private func relationColor(_ relation: String?) -> Color {
    switch relation {
    case "normal": return HealthTheme.color(for: .recovery)
    case "below": return HealthTheme.color(for: .caution)
    case "above": return HealthTheme.color(for: .stable)
    default: return .secondary
    }
}

private let missingColor = Color.secondary.opacity(0.35)

private func hrvWholeText(_ value: Double?) -> String? {
    value.map { String(Int($0.rounded())) }
}

private func baselineRangeText(_ summary: HRVSummary) -> String? {
    metricHeroWholeRangeText(lower: summary.baselineLowerBound, upper: summary.baselineUpperBound, unit: "ms")
}

private func trendColor(_ trend: String?) -> Color {
    switch trend {
    case "up": return HealthTheme.color(for: .recovery)
    case "down": return HealthTheme.color(for: .caution)
    case "flat": return .secondary
    default: return .secondary
    }
}
