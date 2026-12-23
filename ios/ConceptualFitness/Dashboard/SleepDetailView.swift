import SwiftUI

struct SleepDetailView: View {
    let client: DashboardAPIClient

    var body: some View {
        MetricDetailScreen(
            title: "Sleep",
            metricName: "Sleep",
            timeframeAccessibilityLabel: "Sleep timeframe",
            timeframes: ScoreTimeframe.allCases,
            initialTimeframe: .day,
            backendBaseURL: client.baseURL,
            cached: { client.cachedDetail(.sleep, date: $0, timeframe: $1) },
            load: client.loadSleepDetail
        ) { detail, timeframe in
            VStack(alignment: .leading, spacing: 18) {
                SleepSummaryPanel(detail: detail)
                SleepChartPanel(detail: detail, timeframe: timeframe)
                if detail.chart.kind == "stage_timeline", !detail.chart.points.isEmpty {
                    SleepStageTotalsPanel(points: detail.chart.points)
                }
                ScoreDriverPanel(
                    title: timeframe == .day ? "Drivers" : "Average drivers",
                    items: timeframe == .day
                        ? detail.components.items
                        : detail.components.averageItems,
                    emptyText: "Sleep drivers will appear when enough score data is available.",
                    style: sleepComponentStyle
                )
                SleepContextPanel(context: detail.context, timeframe: timeframe)
                if !detail.reasons.isEmpty {
                    ScoreReasonsPanel(reasons: detail.reasons) { reason in
                        reason.message ?? reason.code?.displayTitle ?? "Sleep changed."
                    }
                }
            }
        }
    }
}

private struct SleepSummaryPanel: View {
    let detail: SleepDetail

    private var isDay: Bool { detail.timeframe == "day" }

    var body: some View {
        let summary = detail.summary
        let sleepText = minutesText(isDay ? summary.sleepMinutes : summary.averageSleepMinutes)

        MetricHeroPanel(
            eyebrow: "Sleep recovery",
            headline: statusHeadline ?? summary.title ?? "Sleep",
            value: sleepText,
            unit: "",
            caption: isDay ? dayTimeRange : "average sleep",
            accent: HealthTheme.sleep,
            stats: [
                MetricHeroStat(title: isDay ? "Sleep" : "Average", value: sleepText),
                isDay
                    ? MetricHeroStat(
                        title: "Target",
                        value: minutesText(summary.targetSleepMinutes)
                    )
                    : MetricHeroStat(title: "Target met", value: targetMetText),
                MetricHeroStat(title: "Debt", value: debtText(summary.sleepDebtMinutes))
            ],
            ring: MetricHeroRing(
                value: summary.primaryValue?.clean,
                unit: "",
                caption: isDay ? "score" : "avg score",
                progress: scoreProgress(summary.primaryValue),
                tint: HealthTheme.sleep,
                accessibilityLabel: "Sleep score \(summary.primaryValue?.clean ?? "no score")"
            ),
            accessibilityLabel: "Sleep \(sleepText)"
        )
    }

    private var dayTimeRange: String {
        guard let bedtime = detail.summary.bedtime, let wake = detail.summary.wakeTime else {
            return "--"
        }
        return "\(bedtime) - \(wake)"
    }

    private var targetMetText: String {
        nightsText(met: detail.summary.targetMetNights, slept: detail.summary.sleptNights)
    }

    private var statusHeadline: String? {
        if let band = detail.summary.sleepBand {
            return band.displayTitle
        }
        if let quality = detail.summary.dataQuality, quality != "missing" {
            return "\(quality.displayTitle) quality"
        }
        if let status = detail.summary.status, status != "missing_data" {
            return status.displayTitle
        }
        return nil
    }
}

private struct SleepChartPanel: View {
    let detail: SleepDetail
    let timeframe: ScoreTimeframe

    var body: some View {
        DetailSection(title: chartTitle, systemImage: nil) {
            switch detail.chart.kind {
            case "stage_timeline":
                if detail.chart.points.isEmpty {
                    StageSummaryBar(items: detail.chart.stageSummary ?? [])
                        .frame(minHeight: 128)
                } else {
                    StageLaneTimelineChart(points: detail.chart.points)
                        .frame(height: 360)
                }
            case "weekly_sleep_pattern":
                WeeklySleepPatternChart(points: detail.chart.points)
                    .frame(height: 232)
            case "monthly_sleep_bars":
                ScoreBarChart(bars: monthlyBars, style: monthlyStyle)
                    .frame(height: 224)
            default:
                ScoreBarChart(bars: dailyBars, style: dailyStyle)
                    .frame(height: timeframe == .month ? 246 : 220)
            }
        }
    }

    private var dailyStyle: ScoreBarStyle {
        ScoreBarStyle(
            spacing: detail.chart.points.count > 20 ? 4 : 7,
            axisSpacing: 6,
            axisLabelHeight: 18,
            axisLabelScale: 0.58,
            fullBarHeight: { $0 - 24 },
            targetFraction: targetFraction(maximum: maximumMinutes(\.durationMinutes)),
            readoutDetailScale: 1,
            emptyText: "Tap a day to inspect its sleep."
        )
    }

    private var monthlyStyle: ScoreBarStyle {
        ScoreBarStyle(
            axisLabelHeight: 18,
            fullBarHeight: { $0 - 24 },
            targetFraction: targetFraction(maximum: maximumMinutes(\.averageSleepMinutes)),
            emptyText: "Tap a month to inspect its average."
        )
    }

    private var dailyBars: [ScoreBar] {
        let points = detail.chart.points
        let maximum = maximumMinutes(\.durationMinutes)
        return points.enumerated().map { index, point in
            let showsLabel = timeframe != .month || index % 5 == 0 || index == points.count - 1
            return bar(
                for: point,
                minutes: point.durationMinutes,
                maximum: maximum,
                axisLabel: showsLabel ? point.label(for: timeframe) : "",
                readoutLabel: point.readoutLabel(for: timeframe),
                band: point.sleepBand,
                color: sleepColor(point.sleepBand)
            )
        }
    }

    private var monthlyBars: [ScoreBar] {
        let maximum = maximumMinutes(\.averageSleepMinutes)
        return detail.chart.points.map { point in
            bar(
                for: point,
                minutes: point.averageSleepMinutes,
                maximum: maximum,
                axisLabel: point.label(for: .year),
                readoutLabel: point.readoutLabel(for: .year),
                band: point.averageScore.map { "\($0)" },
                color: scoreColor(point.averageScore)
            )
        }
    }

    private func bar(
        for point: SleepChartPoint,
        minutes: Double?,
        maximum: Double,
        axisLabel: String,
        readoutLabel: String,
        band: String?,
        color: Color
    ) -> ScoreBar {
        ScoreBar(
            id: point.id,
            axisLabel: axisLabel,
            value: minutes,
            fraction: (minutes ?? 0) / maximum,
            band: band,
            color: color,
            opacity: minutes == nil ? 0.22 : 1,
            readout: minutes.map {
                ScoreReadoutText(value: minutesText($0), detail: readoutLabel)
            }
        )
    }

    private func maximumMinutes(_ minutes: KeyPath<SleepChartPoint, Double?>) -> Double {
        let points = detail.chart.points
        let candidates = points.compactMap { $0[keyPath: minutes] }
            + points.compactMap(\.targetSleepMinutes)
        return max(540, candidates.max() ?? 0)
    }

    private func targetFraction(maximum: Double) -> Double? {
        detail.chart.points.compactMap(\.targetSleepMinutes).average.map { $0 / maximum }
    }

    private func scoreColor(_ score: Double?) -> Color {
        guard let score else { return .secondary }
        if score >= 80 { return .indigo }
        if score >= 60 { return .teal }
        return .orange
    }

    private var chartTitle: String {
        switch detail.chart.kind {
        case "stage_timeline": return "Sleep stages"
        case "weekly_sleep_pattern": return "Sleep pattern"
        case "monthly_sleep_bars": return "Monthly sleep"
        default: return "Daily sleep"
        }
    }
}

private let sleepStageLanes = ["AWAKE", "REM", "LIGHT", "DEEP"]

private struct SleepStageItem {
    let point: SleepChartPoint
    let stage: String?

    var lane: String? {
        stage.flatMap { sleepStageLanes.contains($0) ? $0 : nil }
    }
}

private struct SleepStageTimeline {
    let items: [SleepStageItem]
    let totalMinutes: Double

    init(points: [SleepChartPoint]) {
        let sortedPoints = points.sorted {
            ($0.offsetStartMinutes ?? 0, $0.offsetEndMinutes ?? 0) < ($1.offsetStartMinutes ?? 0, $1.offsetEndMinutes ?? 0)
        }
        items = sortedPoints.map { SleepStageItem(point: $0, stage: normalizedStage($0.stage)) }
        totalMinutes = max(1, sortedPoints.compactMap(\.offsetEndMinutes).max() ?? sortedPoints.reduce(0) { $0 + ($1.durationMinutes ?? 0) })
    }
}

private struct SleepStageLayout {
    let totalMinutes: Double
    let plotWidth: CGFloat
    let plotHeight: CGFloat

    func segmentWidth(for point: SleepChartPoint) -> CGFloat {
        let duration = point.durationMinutes ?? max(0, (point.offsetEndMinutes ?? 0) - (point.offsetStartMinutes ?? 0))
        return max(3, plotWidth * CGFloat(duration / totalMinutes))
    }

    func xOffset(for point: SleepChartPoint) -> CGFloat {
        plotWidth * CGFloat(point.stageStart / totalMinutes)
    }

    func xPosition(for point: SleepChartPoint) -> CGFloat {
        plotWidth * CGFloat(((point.stageStart + point.stageEnd) / 2) / totalMinutes)
    }

    func yCenter(for stage: String) -> CGFloat {
        let index = sleepStageLanes.firstIndex(of: stage) ?? sleepStageLanes.count - 1
        let laneHeight = plotHeight / CGFloat(sleepStageLanes.count)
        return laneHeight * (CGFloat(index) + 0.5)
    }

    var segmentHeight: CGFloat {
        min(28, max(16, plotHeight / CGFloat(sleepStageLanes.count) * 0.44))
    }
}

private struct StageLaneTimelineChart: View {
    private let timeline: SleepStageTimeline
    @State private var selectedIndex: Int?

    private let labelWidth: CGFloat = 54

    init(points: [SleepChartPoint]) {
        timeline = SleepStageTimeline(points: points)
    }

    private var selectedSafeIndex: Int? {
        guard !timeline.items.isEmpty, let selectedIndex else { return nil }
        return min(max(selectedIndex, 0), timeline.items.count - 1)
    }

    var body: some View {
        let selectedSafeIndex = self.selectedSafeIndex
        VStack(alignment: .leading, spacing: 16) {
            readout(for: selectedSafeIndex.map { timeline.items[$0].point })

            GeometryReader { proxy in
                let axisHeight: CGFloat = 22
                let layout = SleepStageLayout(
                    totalMinutes: timeline.totalMinutes,
                    plotWidth: max(1, proxy.size.width - labelWidth),
                    plotHeight: max(1, proxy.size.height - axisHeight)
                )

                ZStack(alignment: .topLeading) {
                    StageLaneBackdrop(timeline: timeline, layout: layout, labelWidth: labelWidth)

                    ForEach(Array(timeline.items.enumerated()), id: \.offset) { index, item in
                        if let stage = item.lane {
                            StageLaneSegment(
                                point: item.point,
                                stage: stage,
                                isSelected: index == selectedSafeIndex,
                                layout: layout
                            )
                            .offset(x: labelWidth)
                        }
                    }

                    if let selectedSafeIndex {
                        ChartInspectionLine(
                            x: labelWidth + layout.xPosition(for: timeline.items[selectedSafeIndex].point),
                            top: 0,
                            height: layout.plotHeight
                        )
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            selectSegment(atX: value.location.x - labelWidth, width: layout.plotWidth)
                        }
                )
            }
        }
    }

    private func readout(for selectedPoint: SleepChartPoint?) -> some View {
        ScoreReadout(
            text: selectedPoint.map { point in
                let clockRange = "\(point.startClock ?? "--") - \(point.endClock ?? "--")"
                return ScoreReadoutText(
                    value: stageTitle(point.stage),
                    detail: "\(clockRange) · \(stageDurationText(point.durationMinutes))"
                )
            },
            valueTint: stageColor(selectedPoint?.stage),
            detailScale: 0.72,
            emptyText: "Drag across the chart to inspect sleep stages."
        )
    }

    private func selectSegment(atX x: CGFloat, width: CGFloat) {
        guard !timeline.items.isEmpty else { return }
        let clampedX = min(max(x, 0), width)
        let minute = Double(clampedX / width) * timeline.totalMinutes
        selectedIndex = timeline.items.enumerated().min { left, right in
            distance(from: minute, to: left.element.point) < distance(from: minute, to: right.element.point)
        }?.offset
    }

    private func distance(from minute: Double, to point: SleepChartPoint) -> Double {
        if minute < point.stageStart { return point.stageStart - minute }
        if minute > point.stageEnd { return minute - point.stageEnd }
        return 0
    }
}

private struct StageLaneSegment: View {
    let point: SleepChartPoint
    let stage: String
    let isSelected: Bool
    let layout: SleepStageLayout

    var body: some View {
        let x = layout.xOffset(for: point)
        let width = layout.segmentWidth(for: point)
        let height = layout.segmentHeight

        RoundedRectangle(cornerRadius: height / 2.6, style: .continuous)
            .fill(stageColor(stage).gradient)
            .frame(width: width, height: height)
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: height / 2.6, style: .continuous)
                        .stroke(HealthTheme.card, lineWidth: 2)
                }
            }
            .shadow(color: stageColor(stage).opacity(isSelected ? 0.35 : 0.16), radius: isSelected ? 8 : 4, y: 2)
            .position(x: x + width / 2, y: layout.yCenter(for: stage))
            .accessibilityLabel("\(stageTitle(stage)), \(point.startClock ?? "--") to \(point.endClock ?? "--"), \(stageDurationText(point.durationMinutes))")
    }
}

private struct StageLaneBackdrop: View {
    let timeline: SleepStageTimeline
    let layout: SleepStageLayout
    let labelWidth: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            laneLabels
            plotBackground
                .offset(x: labelWidth)

            ForEach(Array(timeline.items.enumerated().dropFirst()), id: \.offset) { index, item in
                if let previousStage = timeline.items[index - 1].lane,
                   let currentStage = item.lane,
                   previousStage != currentStage {
                    transitionConnector(from: previousStage, to: currentStage, point: item.point)
                        .offset(x: labelWidth)
                }
            }

            timelineAxis
                .offset(x: labelWidth, y: layout.plotHeight)
        }
    }

    private var laneLabels: some View {
        ZStack(alignment: .topLeading) {
            ForEach(sleepStageLanes, id: \.self) { lane in
                Text(stageTitle(lane))
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: labelWidth - 8, alignment: .leading)
                    .position(x: (labelWidth - 8) / 2, y: layout.yCenter(for: lane))
            }
        }
    }

    private var plotBackground: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.primary.opacity(0.045))
            ForEach(1..<sleepStageLanes.count, id: \.self) { index in
                let y = layout.plotHeight * CGFloat(index) / CGFloat(sleepStageLanes.count)
                Path { path in
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: layout.plotWidth, y: y))
                }
                .stroke(.primary.opacity(0.12), lineWidth: 1)
            }
        }
        .frame(width: layout.plotWidth, height: layout.plotHeight)
    }

    private func transitionConnector(
        from previousStage: String,
        to currentStage: String,
        point: SleepChartPoint
    ) -> some View {
        let x = layout.xOffset(for: point)
        let previousY = layout.yCenter(for: previousStage)
        let currentY = layout.yCenter(for: currentStage)
        let connectorHeight = max(2, abs(currentY - previousY) - layout.segmentHeight * 0.72)

        return Capsule()
            .fill(stageColor(currentStage).opacity(0.16))
            .frame(width: 1.5, height: connectorHeight)
            .position(x: x, y: (previousY + currentY) / 2)
            .accessibilityHidden(true)
    }

    private var timelineAxis: some View {
        HStack {
            Text(timeline.items.first?.point.startClock ?? "--")
            Spacer()
            Text(midpointClock)
            Spacer()
            Text(timeline.items.last?.point.endClock ?? "--")
        }
        .font(.caption.weight(.bold))
        .foregroundStyle(.secondary)
        .frame(width: layout.plotWidth)
    }

    private var midpointClock: String {
        guard let first = timeline.items.first?.point, let start = first.startMinute else { return "--" }
        let middle = start + Int((timeline.totalMinutes / 2).rounded())
        return clockText(forAbsoluteMinute: middle)
    }
}

private struct SleepStageTotal: Identifiable {
    let stage: String
    let minutes: Double

    var id: String { stage }
}

private struct SleepStageTotalsPanel: View {
    let points: [SleepChartPoint]

    private var items: [SleepStageTotal] {
        sleepStageLanes.map { lane in
            SleepStageTotal(
                stage: lane,
                minutes: points.reduce(0) { total, point in
                    normalizedStage(point.stage) == lane ? total + (point.durationMinutes ?? 0) : total
                }
            )
        }
    }

    private var maxMinutes: Double {
        max(1, items.map(\.minutes).max() ?? 0)
    }

    var body: some View {
        DetailSection(title: "Stage totals", systemImage: nil) {
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 7) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(stageTitle(item.stage))
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Text(stageDurationText(item.minutes))
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(stageColor(item.stage))
                            .lineLimit(1)
                    }

                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(.primary.opacity(0.07))
                            Capsule()
                                .fill(stageColor(item.stage).gradient)
                                .frame(width: max(6, proxy.size.width * CGFloat(item.minutes / maxMinutes)))
                        }
                    }
                    .frame(height: 12)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(stageTitle(item.stage)), \(stageDurationText(item.minutes))")
            }
        }
    }
}

private struct StageSummaryBar: View {
    let items: [SleepStageSummary]
    @State private var selectedType: String?

    private var selectedItem: SleepStageSummary? {
        items.first { $0.type == selectedType } ?? items.max { $0.minutes < $1.minutes }
    }

    private var totalMinutes: Double {
        max(1, items.reduce(0) { $0 + $1.minutes })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScoreReadout(
                text: selectedItem.map {
                    ScoreReadoutText(value: minutesText($0.minutes), detail: stageTitle($0.type))
                },
                emptyText: "Stage summary will appear when sleep stages are available."
            )

            GeometryReader { proxy in
                HStack(spacing: 3) {
                    ForEach(items) { item in
                        Button {
                            selectedType = item.type
                        } label: {
                            Rectangle()
                                .fill(stageColor(item.type).gradient)
                                .frame(width: max(6, proxy.size.width * CGFloat(item.minutes / totalMinutes)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(height: 42)

            StageLegend(stages: items.map(\.type))
        }
    }
}

private struct StageLegend: View {
    let stages: [String]

    var body: some View {
        HStack(spacing: 10) {
            ForEach(stages, id: \.self) { stage in
                HStack(spacing: 5) {
                    Circle()
                        .fill(stageColor(stage))
                        .frame(width: 7, height: 7)
                    Text(stageTitle(stage))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}

private struct WeeklySleepPatternChart: View {
    let points: [SleepChartPoint]
    private let scale: SleepPatternScale
    @State private var selectedID: String?

    init(points: [SleepChartPoint]) {
        self.points = points
        scale = SleepPatternScale(points: points)
    }

    private var selectedPoint: SleepChartPoint? {
        points.first { $0.id == selectedID } ?? points.last { $0.durationMinutes != nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScoreReadout(
                text: selectedPoint.flatMap(readoutText),
                detailScale: 0.72,
                emptyText: "Sleep pattern will appear when nights are available."
            )

            GeometryReader { _ in
                let selectedID = selectedPoint?.id
                VStack(spacing: 5) {
                    ForEach(points) { point in
                        HStack(spacing: 10) {
                            Text(point.label(for: .week))
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .frame(width: 34, alignment: .leading)

                            GeometryReader { railProxy in
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(HealthTheme.track)
                                        .frame(height: 10)
                                    if let start = point.sleepStartMinute, let end = point.sleepEndMinute {
                                        Button {
                                            self.selectedID = point.id
                                        } label: {
                                            Capsule()
                                                .fill(sleepColor(point.sleepBand).gradient)
                                                .frame(
                                                    width: max(6, scale.barWidth(start: start, end: end, width: railProxy.size.width)),
                                                    height: point.id == selectedID ? 14 : 10
                                                )
                                        }
                                        .buttonStyle(.plain)
                                        .offset(x: scale.barOffset(start: start, width: railProxy.size.width))
                                        .accessibilityLabel("\(point.label(for: .week)), \(minutesText(point.durationMinutes)) sleep")
                                    }
                                }
                                .clipShape(Capsule())
                            }
                            .frame(height: 16)
                        }
                    }

                    HStack {
                        Text(clockText(forAbsoluteMinute: scale.axisStart))
                        Spacer()
                        Text(clockText(forAbsoluteMinute: scale.axisStart + scale.axisSpan / 2))
                        Spacer()
                        Text(clockText(forAbsoluteMinute: scale.axisEnd))
                    }
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 44)
                }
            }
        }
    }

    private func readoutText(for point: SleepChartPoint) -> ScoreReadoutText? {
        point.durationMinutes.map { duration in
            let clockRange = "\(point.bedtime ?? "--") - \(point.wakeTime ?? "--")"
            return ScoreReadoutText(
                value: minutesText(duration),
                detail: "\(point.label(for: .week)) \(clockRange)"
            )
        }
    }
}

private struct SleepPatternScale {
    private let hasEveningStarts: Bool
    private(set) var axisStart = 20 * 60
    private(set) var axisEnd = 10 * 60 + 1440

    var axisSpan: Int {
        max(60, axisEnd - axisStart)
    }

    init(points: [SleepChartPoint]) {
        let nights = points.compactMap { point -> (start: Int, end: Int)? in
            guard let start = point.sleepStartMinute, let end = point.sleepEndMinute else { return nil }
            return (start, end)
        }
        hasEveningStarts = nights.contains { $0.start >= 12 * 60 }
        axisStart = nights.map { normalized($0.start) }.min() ?? axisStart
        axisEnd = nights.map { normalizedEnd(start: $0.start, end: $0.end) }.max() ?? axisEnd
    }

    private func normalized(_ minute: Int) -> Int {
        hasEveningStarts && minute < 12 * 60 ? minute + 1440 : minute
    }

    func barOffset(start: Int, width: CGFloat) -> CGFloat {
        let value = max(0, min(axisSpan, normalized(start) - axisStart))
        return width * CGFloat(value) / CGFloat(axisSpan)
    }

    func barWidth(start: Int, end: Int, width: CGFloat) -> CGFloat {
        let normalizedStart = normalized(start)
        let duration = max(1, min(axisSpan, normalizedEnd(start: start, end: end) - normalizedStart))
        return width * CGFloat(duration) / CGFloat(axisSpan)
    }

    private func normalizedEnd(start: Int, end: Int) -> Int {
        let normalizedStart = normalized(start)
        var normalizedEnd = normalized(end)
        if normalizedEnd <= normalizedStart {
            normalizedEnd += 1440
        }
        return normalizedEnd
    }
}

private struct SleepContextPanel: View {
    let context: SleepContext
    let timeframe: ScoreTimeframe

    var body: some View {
        ScoreSection(title: "Sleep context", systemImage: "moon.zzz.fill") {
            MetricSummaryRows(rows: rows)
        }
    }

    private var rows: [MetricSummaryItem] {
        let debtPeriod = timeframe == .day ? "week" : timeframe.rawValue
        var rows: [MetricSummaryItem] = [
            ("Sleep target", minutesText(context.adjustedSleepNeedMinutes)),
            ("Sleep debt (\(debtPeriod))", debtText(context.sleepDebtMinutes))
        ]
        if timeframe != .day {
            let nights = nightsText(met: context.targetMetNights, slept: context.sleptNights)
            rows.append(("Target met", nights))
        }
        if let adjusted = context.strainAdjustedNights, adjusted > 0 {
            rows.append(("Strain-adjusted nights", "\(adjusted)"))
        }
        return rows + [
            ("HRV", baselineText(context.hrvBaselineRelation)),
            ("Resting HR", baselineText(context.rhrBaselineRelation)),
            ("Confidence", context.confidencePhase?.displayTitle)
        ]
    }

    private func baselineText(_ relation: String?) -> String? {
        scoreBaselineText(relation) ?? relation?.displayTitle
    }
}

extension SleepChartPoint: ScoreChartPoint {}

private extension SleepChartPoint {
    var stageStart: Double {
        offsetStartMinutes ?? 0
    }

    var stageEnd: Double {
        offsetEndMinutes ?? stageStart + (durationMinutes ?? 0)
    }

    func label(for timeframe: ScoreTimeframe) -> String {
        dateLabel(for: timeframe) ?? stage?.displayTitle ?? "--"
    }

    func readoutLabel(for timeframe: ScoreTimeframe) -> String {
        dateReadoutLabel(for: timeframe) ?? label(for: timeframe)
    }
}

private func nightsText(met: Int?, slept: Int?) -> String {
    guard let met else { return "--" }
    return slept.map { "\(met) / \($0)" } ?? "\(met)"
}

private func minutesText(_ minutes: Double?) -> String {
    guard let minutes else { return "--" }
    let rounded = Int(minutes)
    return "\(rounded / 60)h \(String(format: "%02d", rounded % 60))m"
}

private func stageDurationText(_ minutes: Double?) -> String {
    guard let minutes else { return "--" }
    let rounded = Int(minutes)
    if rounded < 60 {
        return "\(rounded)m"
    }
    return minutesText(minutes)
}

private func debtText(_ minutes: Double?) -> String {
    guard let minutes else { return "--" }
    if minutes <= 0 {
        return "0h"
    }
    return minutesText(minutes)
}

private func normalizedStage(_ stage: String?) -> String? {
    guard let value = stage?.uppercased() else { return nil }
    if value.contains("AWAKE") || value.contains("WAKE") {
        return "AWAKE"
    }
    if value.contains("REM") {
        return "REM"
    }
    if value.contains("DEEP") || value.contains("SLOW") {
        return "DEEP"
    }
    if value.contains("LIGHT") {
        return "LIGHT"
    }
    return value
}

private func stageTitle(_ stage: String?) -> String {
    switch normalizedStage(stage) {
    case "AWAKE": return "Awake"
    case "REM": return "REM"
    case "LIGHT": return "Light"
    case "DEEP": return "Deep"
    default: return stage?.displayTitle ?? "--"
    }
}

private func clockText(forAbsoluteMinute value: Int) -> String {
    let minute = ((value % 1440) + 1440) % 1440
    return String(format: "%02d:%02d", minute / 60, minute % 60)
}

private func sleepColor(_ band: String?) -> Color {
    switch band {
    case "good": return .indigo
    case "fair": return .teal
    case "low": return .orange
    default: return .secondary
    }
}

private func stageColor(_ stage: String?) -> Color {
    switch normalizedStage(stage) {
    case "AWAKE": return .pink
    case "REM": return .cyan
    case "DEEP": return .purple
    case "LIGHT": return .blue
    default: return .secondary
    }
}

private func sleepComponentStyle(for key: String) -> ScoreComponentStyle {
    switch key {
    case "duration": return (.indigo, "clock.fill")
    case "regularity": return (.teal, "calendar.badge.clock")
    case "continuity": return (.blue, "waveform.path")
    case "timing": return (.mint, "moon.stars.fill")
    case "physiology": return (.green, "waveform.path.ecg")
    case "stages": return (.purple, "bed.double.fill")
    default: return (.secondary, "circle.fill")
    }
}

#Preview {
    SleepDetailView(client: DashboardAPIClient())
}
