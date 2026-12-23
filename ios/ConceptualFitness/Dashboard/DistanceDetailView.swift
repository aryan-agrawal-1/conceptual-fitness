import SwiftUI

typealias DistanceDetail = StepsDetail

struct DistanceDetailView: View {
    let client: DashboardAPIClient

    var body: some View {
        MetricDetailScreen(
            title: "Distance",
            metricName: "Distance",
            timeframeAccessibilityLabel: "Distance timeframe",
            timeframes: ScoreTimeframe.allCases,
            initialTimeframe: .day,
            backendBaseURL: client.baseURL,
            cached: { date, timeframe in
                client.cachedDetail(.distance, date: date, timeframe: timeframe)
            },
            load: { date, timeframe in
                try await client.loadDistanceDetail(date: date, timeframe: timeframe)
            },
            prepare: DistanceChartData.init
        ) { detail, chartData, timeframe in
            VStack(alignment: .leading, spacing: 18) {
                DistanceSummaryPanel(detail: detail, chartData: chartData, timeframe: timeframe)
                DistanceChartPanel(detail: detail, chartData: chartData, timeframe: timeframe)
                DistancePatternPanel(detail: detail, chartData: chartData, timeframe: timeframe)
                if timeframe != .day {
                    DistanceConsistencyPanel(detail: detail, chartData: chartData, timeframe: timeframe)
                }
            }
        }
    }
}

private struct DistanceChartData {
    let dailyValues: [Double]
    let dailyPoints: [DistancePeriodPoint]
    let averageDailyPoint: Double?
    let hourlyPoints: [DistanceHourlyPoint]
    let barPoints: [DistanceBarPoint]

    init(detail: DistanceDetail, timeframe: ScoreTimeframe) {
        let elapsedPoints = detail.chart.points.elapsedByDate()
        dailyValues = elapsedPoints.compactMap(\.item.value)
        dailyPoints = DistancePeriodPoint.points(from: elapsedPoints, timeframe: timeframe)
        averageDailyPoint = distanceAverage(dailyPoints.compactMap(\.value))
        hourlyPoints = timeframe == .day ? DistanceHourlyPoint.points(from: detail.intraday.points) : []
        barPoints = timeframe == .day
            ? hourlyPoints.map(\.barPoint)
            : dailyPoints.map { $0.barPoint(for: timeframe) }
    }
}

private struct DistanceSummaryPanel: View {
    @Environment(\.profileUnits) private var units
    let detail: DistanceDetail
    let chartData: DistanceChartData
    let timeframe: ScoreTimeframe

    private var displayPoints: [DistancePeriodPoint] { chartData.dailyPoints }
    private var hourlyPoints: [DistanceHourlyPoint] { chartData.hourlyPoints }
    private var dailyValues: [Double] { chartData.dailyValues }

    private var periodTotal: Double {
        dailyValues.reduce(0, +)
    }

    private var dayTotal: Double? {
        detail.summary.latestValue ?? dailyValues.first
    }

    private var primaryValue: Double? {
        timeframe == .day ? dayTotal : detail.summary.primaryValue
    }

    var body: some View {
        MetricHeroPanel(
            eyebrow: "Distance",
            headline: statusTitle,
            value: units.distanceText(primaryValue),
            unit: "",
            caption: primaryLabel,
            accent: HealthTheme.distance,
            stats: [
                MetricHeroStat(title: totalRowTitle, value: units.distanceText(timeframe == .day ? dayTotal : periodTotal), tint: HealthTheme.distance),
                MetricHeroStat(title: bestRowTitle, value: bestValueText, tint: .green),
                MetricHeroStat(title: "Trend", value: metricHeroTrendText(detail.summary.trend), tint: statusColor)
            ],
            accessibilityLabel: "\(units.distanceText(primaryValue)) \(primaryLabel)"
        )
    }

    private var primaryLabel: String {
        timeframe == .day ? "total distance" : "daily average"
    }

    private var totalRowTitle: String {
        timeframe == .day ? "Today" : "Period total"
    }

    private var bestRowTitle: String {
        if timeframe == .day {
            return "Active hours"
        }
        return timeframe == .year ? "Best month" : "Best day"
    }

    private var bestValueText: String {
        if timeframe == .day {
            let activeHours = hourlyPoints.filter { ($0.value ?? 0) > 0 }.count
            return detail.intraday.available ? "\(activeHours) / 24" : "--"
        }
        guard let best = displayPoints.max(by: { ($0.value ?? 0) < ($1.value ?? 0) }), let value = best.value else {
            return "--"
        }
        return "\(units.distanceText(value)) \(best.shortReadout(for: timeframe))"
    }

    private var statusTitle: String {
        if detail.summary.dataQuality == "missing" || dailyValues.isEmpty {
            return "No data"
        }
        switch detail.summary.trend {
        case "up": return "Distance up"
        case "down": return "Distance down"
        case "flat": return "Steady"
        default: return "Recorded"
        }
    }

    private var statusColor: Color {
        if detail.summary.dataQuality == "missing" || dailyValues.isEmpty { return .secondary }
        switch detail.summary.trend {
        case "up": return .green
        case "down": return .orange
        default: return .mint
        }
    }
}

private struct DistanceChartPanel: View {
    @Environment(\.profileUnits) private var units
    let detail: DistanceDetail
    let chartData: DistanceChartData
    let timeframe: ScoreTimeframe
    @State private var selectedID: String?

    private var periodPoints: [DistancePeriodPoint] { chartData.dailyPoints }
    private var hourlyPoints: [DistanceHourlyPoint] { chartData.hourlyPoints }

    private var selectedPeriodPoint: DistancePeriodPoint? {
        if let selectedID, let point = periodPoints.first(where: { $0.id == selectedID }) {
            return point
        }
        return periodPoints.last(where: { $0.value != nil })
    }

    private var selectedHourlyPoint: DistanceHourlyPoint? {
        if let selectedID, let point = hourlyPoints.first(where: { $0.id == selectedID }) {
            return point
        }
        return hourlyPoints.last(where: { ($0.value ?? 0) > 0 })
    }

    var body: some View {
        DistanceSection(title: chartTitle, systemImage: "chart.bar.fill") {
            if timeframe == .day {
                if detail.intraday.available, hourlyPoints.contains(where: { ($0.value ?? 0) > 0 }) {
                    DistanceBarChart(
                        points: chartData.barPoints,
                        timeframe: timeframe,
                        selectedID: $selectedID
                    )
                    .frame(height: 236)
                    if let selectedHourlyPoint {
                        DistanceSelectedReadout(
                            title: selectedHourlyPoint.readoutLabel,
                            subtitle: "Hourly distance",
                            value: units.distanceText(selectedHourlyPoint.value)
                        )
                    }
                } else {
                    missingChartText
                }
            } else if periodPoints.contains(where: { $0.value != nil }) {
                DistanceBarChart(
                    points: chartData.barPoints,
                    timeframe: timeframe,
                    selectedID: $selectedID
                )
                .frame(height: timeframe == .year ? 224 : 236)
                if let selectedPeriodPoint {
                    DistanceSelectedReadout(
                        title: selectedPeriodPoint.readoutLabel(for: timeframe),
                        subtitle: selectedSubtitle(for: selectedPeriodPoint),
                        value: units.distanceText(selectedPeriodPoint.value)
                    )
                }
            } else {
                missingChartText
            }
        }
    }

    private var chartTitle: String {
        switch timeframe {
        case .day: return "Hourly Distance"
        case .week: return "Daily Distance"
        case .month: return "Daily Distance"
        case .year: return "Monthly Distance"
        }
    }

    private var missingChartText: some View {
        Text("No distance data was detected for this timeframe.")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 160, alignment: .center)
    }

    private func selectedSubtitle(for point: DistancePeriodPoint) -> String {
        let values = periodPoints.compactMap(\.value)
        guard let value = point.value, let average = distanceAverage(values), average > 0 else {
            return "No distance recorded"
        }
        if value == values.max() {
            return timeframe == .year ? "Longest month" : "Longest day"
        }
        if value >= average * 1.15 {
            return "Above average"
        }
        if value <= average * 0.75 {
            return "Below average"
        }
        return "Near average"
    }
}

private struct DistanceBarChart: View {
    let points: [DistanceBarPoint]
    let timeframe: ScoreTimeframe
    @Binding var selectedID: String?

    private var selectedPoint: DistanceBarPoint? {
        if let selectedID, let point = points.first(where: { $0.id == selectedID }) {
            return point
        }
        return points.last(where: { $0.value != nil })
    }

    private var maxValue: Double {
        max(points.compactMap(\.value).max() ?? 0, 100)
    }

    var body: some View {
        GeometryReader { proxy in
            let maxValue = self.maxValue
            let yAxisWidth: CGFloat = 46
            let xAxisHeight: CGFloat = 28
            let plot = CGRect(
                x: yAxisWidth,
                y: 8,
                width: max(proxy.size.width - yAxisWidth, 1),
                height: max(proxy.size.height - xAxisHeight - 10, 120)
            )
            let count = max(points.count, 1)
            let step = plot.width / CGFloat(count)
            let barWidth = max(4, min(timeframe == .year ? 18 : 16, step * 0.62))
            let selectedPoint = self.selectedPoint

            ZStack(alignment: .topLeading) {
                DistanceBarScale(points: points, timeframe: timeframe, plot: plot, maxValue: maxValue)

                ForEach(Array(points.enumerated()), id: \.element.id) { index, point in
                    let value = point.value ?? 0
                    let height = max(value > 0 ? 3 : 0, CGFloat(value / maxValue) * plot.height)
                    DistanceBar(
                        color: barColor(for: point, value: value, selectedID: selectedPoint?.id),
                        size: CGSize(width: barWidth, height: height),
                        position: CGPoint(
                            x: plot.minX + CGFloat(index) * step + step / 2,
                            y: plot.maxY - height / 2
                        ),
                        readoutLabel: point.readoutLabel,
                        value: point.value
                    )
                }

                if let selectedPoint, let selectedIndex = points.firstIndex(where: { $0.id == selectedPoint.id }) {
                    let x = plot.minX + CGFloat(selectedIndex) * step + step / 2
                    Rectangle()
                        .fill(Color.primary.opacity(0.13))
                        .frame(width: 1, height: plot.height)
                        .position(x: x, y: plot.midY)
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

    private func barColor(for point: DistanceBarPoint, value: Double, selectedID: String?) -> Color {
        guard value > 0 else { return distanceMissingColor }
        if point.id == selectedID {
            return .green
        }
        return .mint
    }

    private func nearestPointID(to x: CGFloat, width: CGFloat) -> String? {
        guard let index = SharedChartGeometry.nearestBucketIndex(to: x, width: width, count: points.count) else {
            return nil
        }
        return points[index].id
    }
}

private struct DistanceBarScale: View {
    @Environment(\.profileUnits) private var units
    let points: [DistanceBarPoint]
    let timeframe: ScoreTimeframe
    let plot: CGRect
    let maxValue: Double

    private var yAxisWidth: CGFloat { plot.minX }

    private var tickValues: [Double] {
        [maxValue, maxValue / 2, 0]
    }

    var body: some View {
        let count = max(points.count, 1)
        let step = plot.width / CGFloat(count)

        ZStack(alignment: .topLeading) {
            ForEach(tickValues, id: \.self) { tick in
                let y = plot.maxY - CGFloat(tick / maxValue) * plot.height
                Text(units.distanceText(tick, compact: true))
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(width: yAxisWidth - 6, alignment: .trailing)
                    .position(x: (yAxisWidth - 6) / 2, y: y)
                if tick > 0 {
                    Rectangle()
                        .fill(Color.primary.opacity(0.08))
                        .frame(width: plot.width, height: 1)
                        .position(x: plot.midX, y: y)
                }
            }

            ForEach(xTickIndexes, id: \.self) { index in
                Text(points[index].axisLabel)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(width: timeframe == .year ? 30 : 36)
                    .position(
                        x: plot.minX + CGFloat(index) * step + step / 2,
                        y: plot.maxY + 18
                    )
            }
        }
    }

    private var xTickIndexes: [Int] {
        guard !points.isEmpty else { return [] }
        switch timeframe {
        case .day:
            return [0, 6, 12, 18, 23].filter { $0 < points.count }
        case .week:
            return Array(points.indices)
        case .month:
            return SharedChartGeometry.evenlySpacedIndexes(count: points.count, maxCount: 5)
        case .year:
            return Array(points.indices)
        }
    }
}

private struct DistanceBar: View {
    @Environment(\.profileUnits) private var units
    let color: Color
    let size: CGSize
    let position: CGPoint
    let readoutLabel: String
    let value: Double?

    var body: some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(color.gradient)
            .frame(width: size.width, height: size.height)
            .position(position)
            .accessibilityLabel("\(readoutLabel), \(units.distanceText(value))")
    }
}

private struct DistancePatternPanel: View {
    let detail: DistanceDetail
    let chartData: DistanceChartData
    let timeframe: ScoreTimeframe

    private var periodPoints: [DistancePeriodPoint] { chartData.dailyPoints }
    private var hourlyPoints: [DistanceHourlyPoint] { chartData.hourlyPoints }

    var body: some View {
        DistanceSection(title: title, systemImage: "square.grid.3x3.fill") {
            switch timeframe {
            case .day:
                if detail.intraday.available, hourlyPoints.contains(where: { ($0.value ?? 0) > 0 }) {
                    VStack(spacing: 10) {
                        ForEach(daySegments) { segment in
                            DistanceDistributionRow(item: segment)
                        }
                    }
                } else {
                    emptyText
                }
            case .week:
                HStack(spacing: 9) {
                    ForEach(periodPoints) { point in
                        DistancePatternDot(point: point, timeframe: timeframe, averageValue: chartData.averageDailyPoint)
                            .frame(maxWidth: .infinity)
                    }
                }
                DistancePatternLegend()
            case .month:
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 7), spacing: 10) {
                    ForEach(periodPoints) { point in
                        DistancePatternDot(point: point, timeframe: timeframe, averageValue: chartData.averageDailyPoint)
                    }
                }
                DistancePatternLegend()
            case .year:
                HStack(spacing: 8) {
                    ForEach(periodPoints) { point in
                        DistancePatternDot(point: point, timeframe: timeframe, averageValue: chartData.averageDailyPoint)
                            .frame(maxWidth: .infinity)
                    }
                }
                DistancePatternLegend()
            }
        }
    }

    private var title: String {
        switch timeframe {
        case .day: return "Movement Timeline"
        case .week: return "Week Pattern"
        case .month: return "Month Pattern"
        case .year: return "Seasonality"
        }
    }

    private var daySegments: [DistanceDistributionItem] {
        let segments: [(String, String, ClosedRange<Int>)] = [
            ("Morning", "sunrise.fill", 0...11),
            ("Afternoon", "sun.max.fill", 12...16),
            ("Evening", "sunset.fill", 17...23)
        ]
        let total = max(hourlyPoints.reduce(0) { $0 + ($1.value ?? 0) }, 1)
        return segments.map { title, icon, hours in
            let value = hourlyPoints
                .filter { hours.contains($0.hour) }
                .reduce(0) { $0 + ($1.value ?? 0) }
            return DistanceDistributionItem(
                title: title,
                systemImage: icon,
                value: value,
                ratio: value / total
            )
        }
    }

    private var emptyText: some View {
        Text("No hourly distance data was detected for this day.")
            .font(.subheadline)
            .foregroundStyle(.secondary)
    }
}

private struct DistanceConsistencyPanel: View {
    @Environment(\.profileUnits) private var units
    let detail: DistanceDetail
    let chartData: DistanceChartData
    let timeframe: ScoreTimeframe

    private var periodPoints: [DistancePeriodPoint] { chartData.dailyPoints }
    private var dailyValues: [Double] { chartData.dailyValues }

    private var periodTotal: Double {
        dailyValues.reduce(0, +)
    }

    var body: some View {
        DistanceSection(title: "Distance & Consistency", systemImage: "checkmark.seal.fill") {
            VStack(spacing: 10) {
                DistanceContextRow(title: totalTitle, value: units.distanceText(periodTotal))
                DistanceContextRow(title: averageTitle, value: units.distanceText(averageValue))
                DistanceContextRow(title: "Active days", value: "\(activeDays) / \(dailyValues.count)")
                DistanceContextRow(title: "Best \(bestUnit)", value: bestValueText)
                DistanceContextRow(title: previousTitle, value: previousText)
                if let validDays = detail.summary.validDays, let periodDays = detail.summary.periodDays {
                    DistanceContextRow(title: "Recorded", value: "\(validDays) / \(periodDays) days")
                }
            }
        }
    }

    private var totalTitle: String {
        timeframe == .year ? "Year total" : "Total distance"
    }

    private var averageTitle: String {
        timeframe == .year ? "Daily average" : "Daily average"
    }

    private var averageValue: Double? {
        detail.summary.primaryValue
    }

    private var activeDays: Int {
        dailyValues.filter { $0 > 0 }.count
    }

    private var bestUnit: String {
        timeframe == .year ? "month" : "day"
    }

    private var bestValueText: String {
        guard let best = periodPoints.max(by: { ($0.value ?? 0) < ($1.value ?? 0) }), let value = best.value else {
            return "--"
        }
        return "\(units.distanceText(value)) \(best.shortReadout(for: timeframe))"
    }

    private var previousTitle: String {
        switch timeframe {
        case .day: return "Previous day"
        case .week: return "Previous week"
        case .month: return "Previous month"
        case .year: return "Previous year"
        }
    }

    private var previousText: String {
        guard let change = detail.summary.absoluteChange else {
            return "No prior data"
        }
        let prefix = change > 0 ? "+" : ""
        return "\(prefix)\(units.distanceText(change)) avg/day"
    }
}

private typealias DistanceSelectedReadout = SelectedChartReadout
private typealias DistanceSummaryRow = MetricSummaryRow
private typealias DistanceTrendRow = MetricTrendRow
private typealias DistanceContextRow = MetricSummaryRow
private typealias DistanceSection<Content: View> = DetailSection<Content>

private struct DistanceDistributionItem: Identifiable {
    let id = UUID()
    let title: String
    let systemImage: String
    let value: Double
    let ratio: Double
}

private struct DistanceDistributionRow: View {
    @Environment(\.profileUnits) private var units
    let item: DistanceDistributionItem

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: item.systemImage)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.mint)
                .frame(width: 28, height: 28)
                .background(Color.mint.opacity(0.13), in: Circle())

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(units.distanceText(item.value))
                        .font(.subheadline.weight(.bold))
                        .monospacedDigit()
                }
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.08))
                        Capsule()
                            .fill(Color.mint.gradient)
                            .frame(width: proxy.size.width * min(max(item.ratio, 0), 1))
                    }
                }
                .frame(height: 6)
            }
        }
    }
}

private struct DistancePatternDot: View {
    @Environment(\.profileUnits) private var units
    let point: DistancePeriodPoint
    let timeframe: ScoreTimeframe
    let averageValue: Double?

    var body: some View {
        VStack(spacing: 7) {
            Circle()
                .fill(patternColor)
                .frame(width: timeframe == .month ? 11 : 13, height: timeframe == .month ? 11 : 13)
            Text(point.axisLabel(for: timeframe))
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .accessibilityLabel("\(point.readoutLabel(for: timeframe)), \(units.distanceText(point.value))")
    }

    private var patternColor: Color {
        guard let value = point.value, value > 0 else { return distanceMissingColor }
        guard let averageValue, averageValue > 0 else { return .mint }
        if value >= averageValue * 1.15 { return .green }
        if value <= averageValue * 0.75 { return Color.mint.opacity(0.42) }
        return .mint
    }
}

private struct DistancePatternLegend: View {
    private let items: [(String, Color)] = [
        ("Long", .green),
        ("Typical", .mint),
        ("Light", Color.mint.opacity(0.42)),
        ("Missing", distanceMissingColor)
    ]

    var body: some View {
        HStack(spacing: 10) {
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

private struct DistanceHourlyPoint: Identifiable {
    let id: String
    let hour: Int
    let value: Double?

    var axisLabel: String {
        String(format: "%02d", hour)
    }

    var readoutLabel: String {
        "\(String(format: "%02d:00", hour))-\(String(format: "%02d:00", (hour + 1) % 24))"
    }

    var barPoint: DistanceBarPoint {
        DistanceBarPoint(id: id, axisLabel: axisLabel, readoutLabel: readoutLabel, value: value)
    }

    static func points(from rawPoints: [StepsIntradayPoint]) -> [DistanceHourlyPoint] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: rawPoints) { point -> Int in
            guard let date = DashboardFormatters.parseBackendDateTime(point.bucketStart) else { return -1 }
            return calendar.component(.hour, from: date)
        }
        return (0..<24).map { hour in
            let items = grouped[hour] ?? []
            let total = items.reduce(0.0) { $0 + ($1.value ?? 0) }
            return DistanceHourlyPoint(
                id: "hour-\(hour)",
                hour: hour,
                value: items.isEmpty ? nil : total
            )
        }
    }
}

private struct DistancePeriodPoint: Identifiable {
    let id: String
    let date: Date?
    let monthStartDate: Date?
    let value: Double?

    func axisLabel(for timeframe: ScoreTimeframe) -> String {
        if timeframe == .year, let monthStartDate {
            return ScoreDateFormatters.month.string(from: monthStartDate)
        }
        guard let date else { return "--" }
        switch timeframe {
        case .day:
            return ScoreDateFormatters.weekday.string(from: date)
        case .week:
            return ScoreDateFormatters.weekday.string(from: date)
        case .month:
            return ScoreDateFormatters.dayOfMonth.string(from: date)
        case .year:
            return ScoreDateFormatters.month.string(from: date)
        }
    }

    func readoutLabel(for timeframe: ScoreTimeframe) -> String {
        if timeframe == .year, let monthStartDate {
            return ScoreDateFormatters.monthYear.string(from: monthStartDate)
        }
        guard let date else { return "Distance" }
        return timeframe == .week
            ? ScoreDateFormatters.weekdayDate.string(from: date)
            : ScoreDateFormatters.compactDate.string(from: date)
    }

    func shortReadout(for timeframe: ScoreTimeframe) -> String {
        if timeframe == .year, let monthStartDate {
            return ScoreDateFormatters.month.string(from: monthStartDate)
        }
        guard let date else { return "" }
        return timeframe == .week
            ? ScoreDateFormatters.weekday.string(from: date)
            : ScoreDateFormatters.compactDate.string(from: date)
    }

    func barPoint(for timeframe: ScoreTimeframe) -> DistanceBarPoint {
        DistanceBarPoint(
            id: id,
            axisLabel: axisLabel(for: timeframe),
            readoutLabel: readoutLabel(for: timeframe),
            value: value
        )
    }

    static func points(
        from elapsedPoints: [(date: Date, item: BaselineMetricChartPoint)],
        timeframe: ScoreTimeframe
    ) -> [DistancePeriodPoint] {
        guard timeframe == .year else {
            return elapsedPoints.map { date, point in
                DistancePeriodPoint(
                    id: point.date ?? point.id,
                    date: date,
                    monthStartDate: nil,
                    value: point.value
                )
            }
        }

        return ScoreDateFormatters.groupedByMonth(elapsedPoints).map { month, points in
            let values = points.compactMap(\.value)
            return DistancePeriodPoint(
                id: ScoreDateFormatters.apiDate.string(from: month),
                date: nil,
                monthStartDate: month,
                value: values.isEmpty ? nil : values.reduce(0, +)
            )
        }
    }
}

private struct DistanceBarPoint: Identifiable {
    let id: String
    let axisLabel: String
    let readoutLabel: String
    let value: Double?
}

private func distanceAverage(_ values: [Double]) -> Double? {
    guard !values.isEmpty else { return nil }
    return values.reduce(0, +) / Double(values.count)
}

private let distanceMissingColor = Color.secondary.opacity(0.35)

#Preview {
    NavigationStack {
        DistanceDetailView(client: DashboardAPIClient())
    }
}
