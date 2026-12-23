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
            cached: { date, timeframe in
                client.cachedDetail(.heartRate, date: date, timeframe: timeframe)
            },
            load: { date, timeframe in
                try await client.loadHeartRateDetail(date: date, timeframe: timeframe)
            },
            prepare: HeartRateChartData.init
        ) { detail, chartData, timeframe in
            VStack(alignment: .leading, spacing: 18) {
                HeartRateSummaryPanel(detail: detail, timeframe: timeframe)
                HeartRateChartPanel(intraday: detail.intraday, chartData: chartData, timeframe: timeframe)
                HeartRateZonesExplanationPanel()
                HeartRateZonesPanel(zones: detail.zones)
                HeartRateDriversPanel(detail: detail, timeframe: timeframe)
            }
        }
    }
}

private struct HeartRateSummaryPanel: View {
    let detail: HeartRateDetail
    let timeframe: ScoreTimeframe

    private var latestPoint: HeartRateChartPoint? {
        detail.series.last(where: { $0.value != nil || $0.minValue != nil || $0.maxValue != nil })
    }

    var body: some View {
        MetricHeroPanel(
            eyebrow: "Heart rhythm",
            headline: heroHeadline,
            value: detail.summary.primaryValue?.clean,
            unit: "bpm",
            caption: timeframe == .day ? "daily avg" : timeframe == .year ? "year avg" : "period avg",
            accent: HealthTheme.heartRate,
            stats: [
                MetricHeroStat(title: "Range", value: rangeText ?? "--", tint: HealthTheme.heartRate),
                MetricHeroStat(title: "Trend", value: metricHeroTrendText(detail.summary.trend), tint: heartRateHeroTrendColor(detail.summary.trend)),
                MetricHeroStat(title: timeframe == .day ? "Source" : "Window", value: timeframe == .day ? "Daily summary" : timeframe.title, tint: .secondary)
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
        guard let point = latestPoint, let min = point.minValue, let max = point.maxValue else { return nil }
        return "\(min.clean)-\(max.clean) bpm"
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
            guard let value = point.value, let date = DashboardFormatters.parseBackendDateTime(point.observedAt) else { return nil }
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
    let intraday: HeartRateIntraday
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
            } else if dailyPoints.contains(where: { $0.value != nil || $0.minValue != nil || $0.maxValue != nil }) {
                HeartRateRangeChart(points: dailyPoints, timeframe: timeframe, selectedID: $selectedDailyID)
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
        if timeframe == .day {
            return intraday.available ? "Intraday Heart Rate" : "Daily Heart Rate"
        }
        switch timeframe {
        case .week: return "Average Heart Rate"
        case .month: return "Average Heart Rate"
        case .year: return "Monthly Average Heart Rate"
        case .day: return "Heart Rate"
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
        if let selectedID, let point = points.first(where: { $0.id == selectedID }) {
            return point
        }
        return points.last(where: { $0.value != nil || $0.minValue != nil || $0.maxValue != nil })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let selectedPoint {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(selectedPoint.readoutLabel(for: timeframe))
                            .font(.subheadline.weight(.bold))
                        Text(selectedPoint.rangeText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(selectedPoint.value?.clean ?? "--")
                            .font(.title3.weight(.bold))
                            .monospacedDigit()
                        Text("bpm")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            GeometryReader { proxy in
                let topPadding: CGFloat = 14
                let bottomPadding: CGFloat = 28
                let plotHeight = max(1, proxy.size.height - topPadding - bottomPadding)
                let plotWidth = max(1, proxy.size.width - 36)
                let bounds = heartRateBounds(points.compactMap(\.value)).roundedOutward(to: 5)
                let selectedID = selectedPoint?.id

                ZStack(alignment: .topLeading) {
                    HeartRateRangeGrid(
                        points: points,
                        timeframe: timeframe,
                        bounds: bounds,
                        size: proxy.size,
                        plotWidth: plotWidth,
                        plotHeight: plotHeight,
                        topPadding: topPadding
                    )

                    ForEach(Array(points.enumerated()), id: \.element.id) { index, point in
                        if let value = point.value {
                            HeartRateAverageDot(
                                isSelected: selectedID == point.id,
                                position: CGPoint(
                                    x: xPosition(index: index, count: points.count, width: plotWidth),
                                    y: yPosition(for: value, bounds: bounds, plotHeight: plotHeight, topPadding: topPadding)
                                )
                            )
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let index = nearestIndex(x: value.location.x, width: plotWidth, count: points.count)
                            self.selectedID = points.indices.contains(index) ? points[index].id : self.selectedID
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
    let size: CGSize
    let plotWidth: CGFloat
    let plotHeight: CGFloat
    let topPadding: CGFloat

    var body: some View {
        let guides = [bounds.upperBound, (bounds.lowerBound + bounds.upperBound) / 2, bounds.lowerBound]

        ZStack(alignment: .topLeading) {
            ForEach(guides, id: \.self) { guide in
                let y = yPosition(for: guide, bounds: bounds, plotHeight: plotHeight, topPadding: topPadding)
                Rectangle()
                    .fill(HealthTheme.hairline)
                    .frame(width: plotWidth, height: 1)
                    .position(x: plotWidth / 2, y: y)
                Text(guide.clean)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(HealthTheme.secondaryInk)
                    .monospacedDigit()
                    .frame(width: 30, alignment: .trailing)
                    .position(x: size.width - 15, y: y)
            }

            Path { path in
                path.addLines(points.enumerated().compactMap { index, point in
                    point.value.map { value in
                        CGPoint(
                            x: xPosition(index: index, count: points.count, width: plotWidth),
                            y: yPosition(for: value, bounds: bounds, plotHeight: plotHeight, topPadding: topPadding)
                        )
                    }
                })
            }
            .stroke(.pink, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))

            ForEach(axisTicks) { tick in
                if tick.index < points.count {
                    Text(tick.label)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                        .frame(width: tick.width)
                        .position(
                            x: xPosition(index: tick.index, count: points.count, width: plotWidth),
                            y: topPadding + plotHeight + 18
                        )
                }
            }
        }
    }

    private var axisTicks: [HeartRateAxisTick] {
        guard !points.isEmpty else { return [] }
        switch timeframe {
        case .week:
            return points.enumerated().map { HeartRateAxisTick(index: $0.offset, label: $0.element.axisLabel(for: timeframe), width: 34) }
        case .month:
            let stride = max(1, points.count / 4)
            return points.indices.compactMap { index in
                index % stride == 0 || index == points.count - 1
                    ? HeartRateAxisTick(index: index, label: points[index].axisLabel(for: timeframe), width: 34)
                    : nil
            }
        case .year:
            return points.enumerated().map { HeartRateAxisTick(index: $0.offset, label: $0.element.axisLabel(for: timeframe), width: 28) }
        case .day:
            return [HeartRateAxisTick(index: 0, label: points[0].axisLabel(for: timeframe), width: 46)]
        }
    }
}

private struct HeartRateZonesExplanationPanel: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("What HR Zones Mean", systemImage: "heart.text.square.fill")
                .font(.headline)
            Text("Heart rate zones group your time by intensity, from easy aerobic work through harder threshold efforts.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("More time in higher zones usually means more cardiovascular stress, while lower zones are useful for recovery, base fitness, and steady volume.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelSurface(cornerRadius: 20)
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
        VStack(alignment: .leading, spacing: 16) {
            Text("Drivers")
                .font(.headline)

            HeartRateSleepDriverCard(sleep: detail.drivers.sleep, timeframe: timeframe)

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Label("Workouts", systemImage: "figure.run")
                        .font(.subheadline.weight(.bold))
                    Spacer()
                    Text("\(detail.drivers.workouts.count)")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                }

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
            .background(HealthTheme.track, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelSurface(cornerRadius: 20)
    }
}

private struct HeartRateSleepDriverCard: View {
    let sleep: HeartRateSleepDriver
    let timeframe: ScoreTimeframe

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Label("Sleep", systemImage: "bed.double.fill")
                    .font(.subheadline.weight(.bold))
                Spacer()
                Text(scoreText)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                HeartRateDriverStat(title: timeframe == .day ? "Slept" : "Avg sleep", value: sleepDurationText)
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
        let minutes = timeframe == .day ? sleep.sleepMinutes : sleep.averageSleepMinutes
        return minutes.map { compactDurationText(minutes: $0) } ?? "--"
    }

    private var debtText: String {
        guard let minutes = sleep.sleepDebtMinutes else { return "--" }
        return compactDurationText(minutes: minutes)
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

private struct HeartRateMetricRow: View {
    let title: String
    let value: String?
    let tint: Color

    var body: some View {
        HStack {
            Text(title)
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
            Spacer()
            Text(value ?? "--")
                .font(.caption.weight(.bold))
                .foregroundStyle(tint)
                .monospacedDigit()
        }
    }
}

private struct HeartRateTrendRow: View {
    let trend: String?

    var body: some View {
        HStack {
            Text("Trend")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
            Spacer()
            HStack(spacing: 5) {
                Image(systemName: trendIcon)
                    .font(.caption.weight(.bold))
                Text(trendText)
                    .font(.caption.weight(.bold))
            }
            .foregroundStyle(trendColor)
        }
    }

    private var trendText: String {
        guard let trend, trend != "unknown" else { return "--" }
        return trend == "flat" ? "Steady" : trend.displayTitle
    }

    private var trendIcon: String {
        switch trend {
        case "up": return "chart.line.uptrend.xyaxis"
        case "down": return "chart.line.downtrend.xyaxis"
        case "flat": return "minus"
        default: return "questionmark"
        }
    }

    private var trendColor: Color {
        switch trend {
        case "up": return .orange
        case "down": return .blue
        case "flat": return .secondary
        default: return .secondary
        }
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
                        .frame(width: max(4, proxy.size.width * CGFloat(zone.seconds) / CGFloat(max(1, totalSeconds))))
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
                Text(hrDurationText(seconds: zone.seconds))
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

private struct HeartRateAxisTick: Identifiable {
    let index: Int
    let label: String
    let width: CGFloat

    var id: Int { index }
}

private struct HeartRateDisplayPoint: Identifiable {
    let id: String
    let date: Date?
    let monthStartDate: Date?
    let value: Double?
    let minValue: Double?
    let maxValue: Double?
    let sampleCount: Int

    var rangeText: String {
        guard let minValue, let maxValue else { return "No range" }
        return "\(minValue.clean)-\(maxValue.clean) bpm"
    }

    func axisLabel(for timeframe: ScoreTimeframe) -> String {
        if timeframe == .year, let monthStartDate {
            return ScoreDateFormatters.month.string(from: monthStartDate)
        }
        guard let date else { return "--" }
        switch timeframe {
        case .day:
            return ScoreDateFormatters.weekdayDate.string(from: date)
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
        guard let date else { return "Heart rate" }
        return timeframe == .week
            ? ScoreDateFormatters.weekdayDate.string(from: date)
            : ScoreDateFormatters.compactDate.string(from: date)
    }

    static func points(from rawPoints: [HeartRateChartPoint], timeframe: ScoreTimeframe) -> [HeartRateDisplayPoint] {
        let daily = rawPoints.map { point in
            let date = ScoreDateFormatters.date(fromDay: point.date ?? "")
            return HeartRateDisplayPoint(
                id: point.date ?? point.id,
                date: date,
                monthStartDate: nil,
                value: point.value,
                minValue: point.minValue,
                maxValue: point.maxValue,
                sampleCount: point.sampleCount ?? 0
            )
        }
        guard timeframe == .year else { return daily }

        let datedPoints = daily.compactMap { point in point.date.map { (date: $0, item: point) } }
        return ScoreDateFormatters.groupedByMonth(datedPoints).map { month, points in
            let values = points.compactMap(\.value)
            let mins = points.compactMap(\.minValue)
            let maxes = points.compactMap(\.maxValue)
            return HeartRateDisplayPoint(
                id: ScoreDateFormatters.apiDate.string(from: month),
                date: nil,
                monthStartDate: month,
                value: values.isEmpty ? nil : values.reduce(0, +) / Double(values.count),
                minValue: mins.min(),
                maxValue: maxes.max(),
                sampleCount: points.reduce(0) { $0 + $1.sampleCount }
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
        case (.some(let min), .some(let max)):
            return "\(min.clean)-\(max.clean) bpm"
        case (.some(let min), .none):
            return "\(min.clean)+ bpm"
        case (.none, .some(let max)):
            return "<\(max.clean) bpm"
        default:
            return nil
        }
    }
}

private func heartRateBounds(_ values: [Double]) -> ClosedRange<Double> {
    guard let minValue = values.min(), let maxValue = values.max() else { return 40...180 }
    let lower = max(35, minValue - 8)
    let upper = max(maxValue + 8, lower + 20)
    return lower...upper
}

private func yPosition(
    for value: Double,
    bounds: ClosedRange<Double>,
    plotHeight: CGFloat,
    topPadding: CGFloat
) -> CGFloat {
    topPadding + plotHeight - plotHeight * CGFloat((value - bounds.lowerBound) / max(1, bounds.upperBound - bounds.lowerBound))
}

private func xPosition(index: Int, count: Int, width: CGFloat) -> CGFloat {
    SharedChartGeometry.xPosition(index: index, count: count, width: width)
}

private func nearestIndex(x: CGFloat, width: CGFloat, count: Int) -> Int {
    SharedChartGeometry.nearestIndex(to: x, width: width, count: count) ?? 0
}

private func hrDurationText(seconds: Int?) -> String {
    guard let seconds else { return "--" }
    let hours = seconds / 3600
    let minutes = (seconds % 3600) / 60
    if hours > 0 {
        return "\(hours)h \(minutes)m"
    }
    return "\(minutes)m"
}

private func compactDurationText(minutes: Double) -> String {
    let rounded = max(0, Int(minutes.rounded()))
    let hours = rounded / 60
    let mins = rounded % 60
    if hours > 0 {
        return "\(hours)h \(mins)m"
    }
    return "\(mins)m"
}

private func heartRateHeroTrendColor(_ trend: String?) -> Color {
    switch trend {
    case "up":
        return HealthTheme.color(for: .caution)
    case "down":
        return HealthTheme.color(for: .stable)
    case "flat":
        return .secondary
    default:
        return .secondary
    }
}
