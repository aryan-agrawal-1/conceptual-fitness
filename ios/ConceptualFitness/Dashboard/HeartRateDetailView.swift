import SwiftUI

struct HeartRateDetailView: View {
    let client: DashboardAPIClient

    var body: some View {
        MetricDetailScreen(
            title: "Heart Rate",
            metricName: "Heart Rate",
            timeframeAccessibilityLabel: "Heart rate timeframe",
            timeframes: ScoreTimeframe.allCases,
            initialTimeframe: .day,
            backendBaseURL: client.baseURL,
            cached: { client.cachedDetail(.heartRate, date: $0, timeframe: $1) },
            load: client.loadHeartRateDetail,
            prepare: HeartRateChartData.init
        ) { detail, chartData, timeframe in
            VStack(alignment: .leading, spacing: 18) {
                HeartRateSummaryPanel(detail: detail, timeframe: timeframe)
                HeartRateChartPanel(
                    intraday: detail.intraday,
                    chartData: chartData,
                    timeframe: timeframe
                )
                MetricExplanationPanel(
                    title: "What HR Zones Mean",
                    systemImage: "heart.text.square.fill",
                    paragraphs: [
                        "Heart rate zones group your time by intensity, from easy aerobic work through harder threshold efforts.",
                        "More time in higher zones usually means more cardiovascular stress, while lower zones are useful for recovery, base fitness, and steady volume."
                    ]
                )
                HeartRateZonesPanel(zones: detail.zones)
                HeartRateDriversPanel(detail: detail, timeframe: timeframe)
            }
        }
    }
}

private struct HeartRateSummaryPanel: View {
    let detail: HeartRateDetail
    let timeframe: ScoreTimeframe

    var body: some View {
        MetricHeroPanel(
            eyebrow: "Heart rhythm",
            headline: heroHeadline,
            value: detail.summary.primaryValue?.clean,
            unit: "bpm",
            caption: timeframe == .day ? "daily avg" : timeframe == .year ? "year avg" : "period avg",
            accent: HealthTheme.heartRate,
            stats: [
                MetricHeroStat(title: "Range", value: rangeText ?? "--"),
                MetricHeroStat(title: "Trend", value: metricHeroTrendText(detail.summary.trend)),
                MetricHeroStat(
                    title: timeframe == .day ? "Source" : "Window",
                    value: timeframe == .day ? "Daily summary" : timeframe.title
                )
            ],
            accessibilityLabel: "Average heart rate \(detail.summary.primaryValue?.clean ?? "no value") beats per minute"
        )
    }

    private var heroHeadline: String {
        switch timeframe {
        case .day: return "Today’s rate"
        case .week: return "Weekly rhythm"
        case .month: return "Monthly rhythm"
        case .year: return "Yearly rhythm"
        }
    }

    private var rangeText: String? {
        let latestPoint = detail.series.last { point in
            point.value != nil || point.minValue != nil || point.maxValue != nil
        }
        return heartRateRangeText(min: latestPoint?.minValue, max: latestPoint?.maxValue)
    }
}

private struct HeartRateChartData {
    let dailyPoints: [HeartRateDisplayPoint]
    let intradayPlot: HeartRatePlot?

    init(detail: HeartRateDetail, timeframe: ScoreTimeframe) {
        dailyPoints = HeartRateDisplayPoint.points(from: detail.series, timeframe: timeframe)
        intradayPlot = timeframe == .day && detail.intraday.available
            ? Self.intradayPlot(from: detail.intraday.points)
            : nil
    }

    private static func intradayPlot(from points: [HeartRateIntradayPoint]) -> HeartRatePlot {
        let samples = points.compactMap { point -> (date: Date, value: Double)? in
            guard let value = point.value,
                  let date = DashboardFormatters.parseBackendDateTime(point.observedAt)
            else {
                return nil
            }
            return (date, value)
        }
        let first = samples.first?.date ?? .distantPast
        let duration = max(1, samples.last?.date.timeIntervalSince(first) ?? 1)
        let bounds = heartRateBounds(samples.map(\.value))
        return HeartRatePlot(
            points: samples.enumerated().map { index, sample in
                HeartRatePlotPoint(
                    index: index,
                    date: sample.date,
                    value: sample.value,
                    progress: duration > 1
                        ? sample.date.timeIntervalSince(first) / duration
                        : Double(index) / Double(max(1, samples.count - 1))
                )
            },
            bounds: bounds,
            bands: HeartRateZoneBand.equalBands(in: bounds)
        )
    }
}

private struct HeartRateChartPanel: View {
    let intraday: MetricIntraday<HeartRateIntradayPoint>
    let chartData: HeartRateChartData
    let timeframe: ScoreTimeframe
    @State private var selectedDailyID: String?

    private var dailyPoints: [HeartRateDisplayPoint] { chartData.dailyPoints }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Label(chartTitle, systemImage: "chart.xyaxis.line")
                    .font(.headline)
                Spacer()
                if timeframe == .day, !intraday.available {
                    Text("Daily summary")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                }
            }

            if let intradayPlot = chartData.intradayPlot {
                HeartRateIntradayChart(plot: intradayPlot)
                    .frame(height: 236)
            } else if dailyPoints.contains(where: \.hasData) {
                HeartRateRangeChart(
                    points: dailyPoints,
                    timeframe: timeframe,
                    selectedID: $selectedDailyID
                )
                    .frame(height: 236)
                if timeframe == .day {
                    Text("Minute-level heart rate is retained for \(intraday.retentionDays ?? 14) days. Older days use durable daily averages and ranges.")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("No heart-rate data was detected for this timeframe.")
                    .font(.subheadline.weight(.semibold))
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
        case .day: return intraday.available ? "Intraday Heart Rate" : "Daily Heart Rate"
        case .week, .month: return "Average Heart Rate"
        case .year: return "Monthly Average Heart Rate"
        }
    }
}

private struct HeartRateIntradayChart: View {
    let plot: HeartRatePlot
    @State private var selectedProgress: Double?

    var body: some View {
        let selectedPoint = selectedProgress.map(plot.nearestPoint) ?? plot.points.last
        VStack(alignment: .leading, spacing: 12) {
            readout(for: selectedPoint)

            GeometryReader { proxy in
                let frame = HeartRatePlotFrame(size: proxy.size, topPadding: 12)

                ZStack(alignment: .topLeading) {
                    HeartRateIntradayBands(plot: plot, frame: frame)
                    HeartRatePlotLine(plot: plot, frame: frame, lineWidth: 2)
                    if let selectedPoint {
                        HeartRatePlotMarker(point: selectedPoint, plot: plot, frame: frame)
                    }
                    HeartRatePlotAxis(plot: plot, frame: frame)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            selectedProgress = min(1, max(0, value.location.x / frame.plotWidth))
                        }
                )
            }
        }
    }

    @ViewBuilder
    private func readout(for selectedPoint: HeartRatePlotPoint?) -> some View {
        if let selectedPoint {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(selectedPoint.value.clean) bpm")
                    .font(.subheadline.weight(.bold))
                    .monospacedDigit()
                Text(selectedPoint.timeLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        } else {
            Text("Drag across the chart to inspect heart rate.")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
        }
    }
}

private struct HeartRateIntradayBands: View {
    let plot: HeartRatePlot
    let frame: HeartRatePlotFrame

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(plot.bands) { band in
                let top = frame.y(for: band.upperBound, in: plot.bounds)
                let bottom = frame.y(for: band.lowerBound, in: plot.bounds)
                let height = max(1, bottom - top)
                Rectangle()
                    .fill(heartRateZoneColor(band.zone).opacity(0.08))
                    .frame(width: frame.plotWidth, height: height)
                    .position(x: frame.plotWidth / 2, y: top + height / 2)

                Text(heartRateZoneShortLabel(band.zone))
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(heartRateZoneColor(band.zone))
                    .position(x: frame.plotWidth + frame.labelGutter / 2, y: top + height / 2)
            }
        }
    }
}

private struct HeartRateRangeChart: View {
    let points: [HeartRateDisplayPoint]
    let timeframe: ScoreTimeframe
    @Binding var selectedID: String?

    private var selectedPoint: HeartRateDisplayPoint? {
        points.first { $0.id == selectedID } ?? points.last(where: \.hasData)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            let selectedPoint = self.selectedPoint
            if let selectedPoint {
                ChartReadout(
                    title: selectedPoint.readoutLabel(for: timeframe),
                    subtitle: selectedPoint.rangeText ?? "No range",
                    subtitleWeight: .semibold,
                    value: selectedPoint.value?.clean ?? "--",
                    unit: "bpm"
                )
            }

            GeometryReader { proxy in
                let plot = CGRect(
                    x: 0,
                    y: 14,
                    width: max(1, proxy.size.width - 36),
                    height: max(1, proxy.size.height - 42)
                )
                let bounds = heartRateBounds(points.compactMap(\.value)).roundedOutward(to: 5)

                ZStack(alignment: .topLeading) {
                    HeartRateRangeGrid(
                        points: points,
                        timeframe: timeframe,
                        bounds: bounds,
                        plot: plot,
                        chartWidth: proxy.size.width
                    )

                    ForEach(Array(points.enumerated()), id: \.element.id) { index, point in
                        if let value = point.value {
                            HeartRateAverageDot(
                                isSelected: selectedPoint?.id == point.id,
                                position: SharedChartGeometry.location(
                                    index: index,
                                    count: points.count,
                                    value: value,
                                    bounds: bounds,
                                    in: plot
                                )
                            )
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            selectedID = SharedChartGeometry
                                .nearestIndex(
                                    to: value.location.x,
                                    width: plot.width,
                                    count: points.count
                                )
                                .map { points[$0].id }
                        }
                )
            }
        }
    }
}

private struct HeartRateAverageDot: View {
    let isSelected: Bool
    let position: CGPoint

    var body: some View {
        Circle()
            .fill(isSelected ? .pink : .primary.opacity(0.45))
            .frame(width: isSelected ? 9 : 5, height: isSelected ? 9 : 5)
            .position(position)
    }
}

private struct HeartRateRangeGrid: View {
    let points: [HeartRateDisplayPoint]
    let timeframe: ScoreTimeframe
    let bounds: ClosedRange<Double>
    let plot: CGRect
    let chartWidth: CGFloat

    var body: some View {
        let middle = (bounds.lowerBound + bounds.upperBound) / 2
        let guides = [bounds.upperBound, middle, bounds.lowerBound]

        ZStack(alignment: .topLeading) {
            ForEach(guides, id: \.self) { guide in
                let y = SharedChartGeometry.yPosition(value: guide, bounds: bounds, in: plot)
                Rectangle()
                    .fill(HealthTheme.hairline)
                    .frame(width: plot.width, height: 1)
                    .position(x: plot.midX, y: y)
                Text(guide.clean)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(HealthTheme.secondaryInk)
                    .monospacedDigit()
                    .frame(width: 30, alignment: .trailing)
                    .position(x: chartWidth - 15, y: y)
            }

            MetricLineShape(values: points.map(\.value), bounds: bounds, connectsGaps: true)
                .stroke(
                    .pink,
                    style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round)
                )
                .placed(in: plot)

            ForEach(axisIndexes, id: \.self) { index in
                Text(points[index].axisLabel(for: timeframe))
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: axisLabelWidth)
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
        switch timeframe {
        case .day:
            return Array(points.indices.prefix(1))
        case .month:
            let stride = max(1, points.count / 4)
            return points.indices.filter { $0 % stride == 0 || $0 == points.count - 1 }
        case .week, .year:
            return Array(points.indices)
        }
    }

    private var axisLabelWidth: CGFloat {
        switch timeframe {
        case .day: return 46
        case .week, .month: return 34
        case .year: return 28
        }
    }
}

private struct HeartRateZonesPanel: View {
    let zones: HeartRateZonesSummary

    private var activeZones: [WorkoutHeartRateZone] {
        zones.items.filter { $0.seconds > 0 }
    }

    private var totalSeconds: Int {
        zones.items.reduce(0) { $0 + $1.seconds }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text("Heart Rate Zones")
                    .font(.headline)
                Spacer()
                Text(zoneSourceText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            if activeZones.isEmpty {
                Text("Zone time will appear when workouts in this range include provider or inferred zone data.")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 90, alignment: .center)
            } else {
                HeartRateZoneStackedBar(zones: activeZones, totalSeconds: totalSeconds)
                    .frame(height: 16)

                VStack(spacing: 10) {
                    ForEach(zones.items) { zone in
                        HeartRateZoneRow(zone: zone, totalSeconds: totalSeconds)
                    }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelSurface(cornerRadius: 20)
    }

    private var zoneSourceText: String {
        switch zones.source {
        case "provider_workout_summary": return "Provider workouts"
        case "time_in_heart_rate_zone": return "Time-in-zone data"
        case "heart_rate_reserve_inferred": return "Estimated workouts"
        case "mixed_workouts": return "Mixed workout data"
        case "workouts": return "Workouts"
        case .some(let value): return value.displayTitle
        case .none: return "Workouts"
        }
    }
}

private struct HeartRateDriversPanel: View {
    let detail: HeartRateDetail
    let timeframe: ScoreTimeframe

    var body: some View {
        DetailSection(title: "Drivers", systemImage: nil, spacing: 16) {
            HeartRateSleepDriverCard(sleep: detail.drivers.sleep, timeframe: timeframe)

            VStack(alignment: .leading, spacing: 10) {
                HeartRateDriverHeader(
                    title: "Workouts",
                    systemImage: "figure.run",
                    detail: "\(detail.drivers.workouts.count)"
                )

                if detail.drivers.workouts.isEmpty {
                    Text("No workouts were recorded in this range.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(detail.drivers.workouts.prefix(5)) { workout in
                        NavigationLink(value: AppRoute.workout(workout.id)) {
                            WorkoutSummaryRow(workout: workout, presentation: .compact)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(14)
            .background(
                HealthTheme.track,
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
        }
    }
}

private struct HeartRateSleepDriverCard: View {
    let sleep: HeartRateSleepDriver
    let timeframe: ScoreTimeframe

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HeartRateDriverHeader(title: "Sleep", systemImage: "bed.double.fill", detail: scoreText)

            HStack(spacing: 12) {
                HeartRateDriverStat(
                    title: timeframe == .day ? "Slept" : "Avg sleep",
                    value: sleepDurationText
                )
                HeartRateDriverStat(title: "Debt", value: debtText)
            }
        }
        .padding(14)
        .background(HealthTheme.track, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var scoreText: String {
        let value = timeframe == .day ? sleep.latestScore : sleep.averageScore
        return value.map { "Score \($0.clean)" } ?? "No score"
    }

    private var sleepDurationText: String {
        sleepText(timeframe == .day ? sleep.sleepMinutes : sleep.averageSleepMinutes)
    }

    private var debtText: String {
        sleepText(sleep.sleepDebtMinutes)
    }

    private func sleepText(_ minutes: Double?) -> String {
        minutes.map { durationText(minutes: max(0, Int($0.rounded()))) } ?? "--"
    }
}

private struct HeartRateDriverHeader: View {
    let title: String
    let systemImage: String
    let detail: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.bold))
            Spacer()
            Text(detail)
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
        }
    }
}

private struct HeartRateDriverStat: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(value)
                .font(.subheadline.weight(.bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.65)
            Text(title)
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct HeartRateZoneStackedBar: View {
    let zones: [WorkoutHeartRateZone]
    let totalSeconds: Int

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 3) {
                ForEach(zones) { zone in
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(heartRateZoneColor(zone.zone).gradient)
                        .frame(width: max(
                            4,
                            proxy.size.width * CGFloat(zone.seconds) / CGFloat(max(1, totalSeconds))
                        ))
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

private struct HeartRateZoneRow: View {
    let zone: WorkoutHeartRateZone
    let totalSeconds: Int

    private var ratio: Double {
        Double(zone.seconds) / Double(max(1, totalSeconds))
    }

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(heartRateZoneColor(zone.zone))
                .frame(width: 10, height: 10)

            VStack(alignment: .leading, spacing: 2) {
                Text(zone.hrZoneDisplayTitle)
                    .font(.subheadline.weight(.bold))
                if let thresholdText = zone.hrThresholdText {
                    Text(thresholdText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Text(durationText(minutes: zone.seconds / 60))
                    .font(.subheadline.weight(.bold))
                    .monospacedDigit()
                Text("\(Int((ratio * 100).rounded()))%")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }
}

private struct HeartRateDisplayPoint: Identifiable {
    let id: String
    let date: Date?
    let value: Double?
    let minValue: Double?
    let maxValue: Double?

    var hasData: Bool {
        value != nil || minValue != nil || maxValue != nil
    }

    var rangeText: String? {
        heartRateRangeText(min: minValue, max: maxValue)
    }

    func axisLabel(for timeframe: ScoreTimeframe) -> String {
        guard let date else { return "--" }
        return timeframe == .day
            ? ScoreDateFormatters.weekdayDate.string(from: date)
            : ScoreDateFormatters.axisLabel(for: date, timeframe: timeframe)
    }

    func readoutLabel(for timeframe: ScoreTimeframe) -> String {
        guard let date else { return "Heart rate" }
        return ScoreDateFormatters.readoutLabel(
            for: date,
            timeframe: timeframe,
            showsWeekday: timeframe == .week
        )
    }

    static func points(
        from rawPoints: [HeartRateChartPoint],
        timeframe: ScoreTimeframe
    ) -> [HeartRateDisplayPoint] {
        let daily = rawPoints.map { point in
            HeartRateDisplayPoint(
                id: point.date ?? point.id,
                date: point.date.flatMap(ScoreDateFormatters.date(fromDay:)),
                value: point.value,
                minValue: point.minValue,
                maxValue: point.maxValue
            )
        }
        guard timeframe == .year else { return daily }

        let datedPoints = daily.compactMap { point in point.date.map { (date: $0, item: point) } }
        return ScoreDateFormatters.groupedByMonth(datedPoints).map { month, points in
            HeartRateDisplayPoint(
                id: ScoreDateFormatters.apiDate.string(from: month),
                date: month,
                value: points.compactMap(\.value).average,
                minValue: points.compactMap(\.minValue).min(),
                maxValue: points.compactMap(\.maxValue).max()
            )
        }
    }
}

private extension WorkoutHeartRateZone {
    var hrZoneDisplayTitle: String {
        switch zone {
        case "zone_1": return "Zone 1"
        case "zone_2": return "Zone 2"
        case "zone_3": return "Zone 3"
        case "zone_4": return "Zone 4"
        default: return zone.displayTitle
        }
    }

    var hrThresholdText: String? {
        guard let thresholds, let threshold = thresholds[zone] else { return nil }
        switch (threshold.minBPM, threshold.maxBPM) {
        case (.some(let min), .none): return "\(min.clean)+ bpm"
        case (.none, .some(let max)): return "<\(max.clean) bpm"
        default: return heartRateRangeText(min: threshold.minBPM, max: threshold.maxBPM)
        }
    }
}

private func heartRateRangeText(min: Double?, max: Double?) -> String? {
    guard let min, let max else { return nil }
    return "\(min.clean)-\(max.clean) bpm"
}

private func heartRateBounds(_ values: [Double]) -> ClosedRange<Double> {
    guard let minValue = values.min(), let maxValue = values.max() else { return 40...180 }
    let lower = max(35, minValue - 8)
    let upper = max(maxValue + 8, lower + 20)
    return lower...upper
}

private func durationText(minutes: Int) -> String {
    let hours = minutes / 60
    return hours > 0 ? "\(hours)h \(minutes % 60)m" : "\(minutes)m"
}
