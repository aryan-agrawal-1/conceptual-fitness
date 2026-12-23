import SwiftUI

struct StrainDetailView: View {
    let client: DashboardAPIClient

    var body: some View {
        MetricDetailScreen(
            title: "Strain",
            metricName: "Strain",
            timeframeAccessibilityLabel: "Strain timeframe",
            timeframes: StrainTimeframe.allCases,
            initialTimeframe: .week,
            backendBaseURL: client.baseURL,
            cached: { client.cachedDetail(.strain, date: $0, timeframe: $1) },
            load: client.loadStrainDetail
        ) { detail, timeframe in
            VStack(alignment: .leading, spacing: 18) {
                StrainSummaryPanel(detail: detail)
                StrainChartPanel(detail: detail)
                ScoreExplanationPanel(text: "Strain is your body's training load. It helps you understand whether you're building steadily, taking it easy, or pushing beyond your usual range.")
                if detail.timeframe != "day" {
                    StrainComponentPanel(items: detail.components.items)
                }
                StrainContributorsPanel(workouts: detail.contributors, timeframe: timeframe, client: client)
                StrainTrainingContextPanel(context: detail.trainingContext)
            }
        }
    }
}

private struct StrainSummaryPanel: View {
    let detail: StrainDetail

    var body: some View {
        MetricHeroPanel(
            eyebrow: "Training load",
            headline: heroHeadline,
            value: primaryLoadText,
            unit: "load",
            caption: heroCaption,
            accent: HealthTheme.strain,
            stats: heroStats,
            ring: MetricHeroRing(
                value: ringValueText,
                unit: ringUnit,
                caption: ringCaption,
                progress: ringProgress,
                tint: ringTint,
                accessibilityLabel: "Strain \(ringValueText ?? "no data")"
            ),
            accessibilityLabel: "Strain load \(primaryLoadText ?? "no data")"
        )
    }

    private var primaryLoadText: String? {
        primaryLoad?.clean
    }

    private var primaryLoad: Double? {
        switch detail.timeframe {
        case "week":
            return detail.summary.progressLoadPoints ?? detail.summary.loadPoints
        case "month", "year":
            return detail.summary.averageWeeklyLoad
        default:
            return detail.summary.primaryValue ?? detail.summary.loadPoints
        }
    }

    private var heroCaption: String {
        switch detail.timeframe {
        case "week": return "current load"
        case "month", "year": return "weekly average"
        default: return "today"
        }
    }

    private var heroHeadline: String {
        if let paceHeadline {
            return paceHeadline
        }
        return statusHeadline ?? detail.summary.title ?? detail.timeframe.displayTitle
    }

    private var loadBand: String? {
        detail.summary.loadBand ?? detail.trainingContext.latestLoadBand
    }

    private var showsTargetProgress: Bool {
        detail.timeframe == "week" && detail.summary.targetLoadPoints != nil
    }

    private var ringValueText: String? {
        showsTargetProgress ? progressPercentText : primaryLoadText
    }

    private var ringUnit: String {
        showsTargetProgress ? "" : "load"
    }

    private var ringCaption: String {
        if showsTargetProgress {
            return "target"
        }
        if detail.timeframe == "month" || detail.timeframe == "year" {
            return "wk avg"
        }
        return heroCaption
    }

    private var ringProgress: Double {
        progressRatio.map { min(max($0, 0), 2) } ?? scoreProgress(primaryLoad)
    }

    private var ringTint: Color {
        switch loadBand {
        case "above", "well_above": HealthTheme.color(for: .risk)
        default: HealthTheme.strain
        }
    }

    private var paceHeadline: String? {
        guard detail.timeframe == "week" || detail.timeframe == "month" || detail.timeframe == "year",
              let progress = progressRatio,
              let expected = expectedProgressForCurrentPeriod
        else { return nil }
        if progress >= 1 { return "Goal met" }
        if progress >= expected * 0.85 && progress <= expected * 1.25 { return "On track" }
        if progress > expected * 1.25 { return "Ahead of pace" }
        return "Behind pace"
    }

    private var progressRatio: Double? {
        if let ratio = detail.summary.progressRatio {
            return ratio
        }
        guard let current = primaryLoad, let target = detail.summary.targetLoadPoints, target > 0 else {
            return nil
        }
        return current / target
    }

    private var expectedProgressForCurrentPeriod: Double? {
        guard let startDate = ScoreDateFormatters.date(fromDay: detail.start),
              let endDate = ScoreDateFormatters.date(fromDay: detail.end)
        else { return nil }

        let calendar = ScoreDateFormatters.calendar
        let start = calendar.startOfDay(for: startDate)
        let end = calendar.startOfDay(for: endDate)
        let today = calendar.startOfDay(for: Date())
        guard start <= today, today <= end else { return nil }

        let elapsedEnd = min(today, end)
        let elapsedDays = (calendar.dateComponents([.day], from: start, to: elapsedEnd).day ?? 0) + 1
        let totalDays = (calendar.dateComponents([.day], from: start, to: end).day ?? 0) + 1
        guard totalDays > 0 else { return nil }
        return min(max(Double(elapsedDays) / Double(totalDays), 0), 1)
    }

    private var heroStats: [MetricHeroStat] {
        let summary = detail.summary
        let band = MetricHeroStat(title: "Band", value: loadBand?.displayTitle ?? "--")
        switch detail.timeframe {
        case "week":
            return [
                MetricHeroStat(title: "Target", value: summary.targetLoadPoints?.clean ?? "--"),
                MetricHeroStat(title: "Progress", value: progressPercentText),
                band
            ]
        case "month", "year":
            return [
                MetricHeroStat(title: "Total", value: summary.loadPoints?.clean ?? "--"),
                MetricHeroStat(title: "Weeks", value: summary.weekCount.map(String.init) ?? "--"),
                band
            ]
        default:
            return [
                MetricHeroStat(title: "Quality", value: summary.dataQuality?.displayTitle ?? "--"),
                MetricHeroStat(title: "Acute", value: summary.acuteLoadPoints?.clean ?? "--"),
                MetricHeroStat(title: "Chronic", value: summary.chronicLoadPoints?.clean ?? "--")
            ]
        }
    }

    private var progressPercentText: String {
        progressRatio.map { "\(Int(($0 * 100).rounded()))%" } ?? "--"
    }

    private var statusHeadline: String? {
        guard detail.timeframe == "day" else { return loadBand?.displayTitle }
        return detail.summary.dataQuality.map { "\($0.displayTitle) quality" }
            ?? detail.summary.status?.displayTitle
    }
}

private struct StrainChartPanel: View {
    let detail: StrainDetail

    var body: some View {
        DetailSection(title: chartTitle, systemImage: nil) {
            if detail.chart.kind == "component_bar" {
                ComponentStackBar(items: detail.components.items)
            } else if detail.chart.kind == "daily_bars" {
                WeeklyStrainLineChart(
                    points: detail.chart.points,
                    targetLoadPoints: detail.chart.targetLoadPoints
                )
                .frame(height: 270)
            } else {
                ScoreBarChart(bars: loadBars, style: loadBarStyle)
                    .frame(height: 190)
            }
        }
    }

    private var loadBarStyle: ScoreBarStyle {
        ScoreBarStyle(
            spacing: detail.timeframe == "year" && detail.chart.points.count > 8 ? 5 : 9,
            axisLabelScale: 0.55,
            selectsFromAxisLabels: true,
            outlinesSelection: true,
            fullBarHeight: { $0 * 0.68 },
            readoutValueScale: 0.78,
            readoutDetailScale: 0.75,
            emptyText: "Tap a bar to see its load."
        )
    }

    private var loadBars: [ScoreBar] {
        let points = detail.chart.points
        let timeframe = detail.timeframe
        let highestLoad = max(points.map(\.chartValue).max() ?? 1, 1)
        return points.map { point in
            let label = point.label(for: timeframe)
            let load = point.readoutValue(for: timeframe)
            let loadText = "\(load.clean) load"
            return ScoreBar(
                id: point.id,
                axisLabel: label,
                value: load,
                fraction: point.chartValue / highestLoad,
                band: point.loadBand,
                color: point.loadBand.map(bandColor) ?? .orange,
                readout: ScoreReadoutText(
                    value: loadText,
                    detail: point.readoutLabel(for: timeframe)
                ),
                accessibilityLabel: "\(label), \(loadText)"
            )
        }
    }

    private func bandColor(_ band: String) -> Color {
        switch band {
        case "below": return .blue
        case "steady": return .green
        case "above": return .orange
        case "well_above": return .red
        default: return .secondary
        }
    }

    private var chartTitle: String {
        switch detail.chart.kind {
        case "component_bar": return "Load sources"
        case "daily_bars": return "Weekly progression"
        case "weekly_bars": return "Weekly load"
        default: return "Average weekly load"
        }
    }
}

private struct WeeklyStrainLineChart: View {
    let targetLoadPoints: Double?
    private let cumulativePoints: [WeeklyLinePoint]
    private let cumulativeLoads: [Double]
    private let guides: [Double]
    private let bounds: ClosedRange<Double>
    @State private var selectedID: String?

    init(points: [StrainChartPoint], targetLoadPoints: Double?) {
        self.targetLoadPoints = targetLoadPoints
        cumulativePoints = Self.cumulativePoints(from: points)
        cumulativeLoads = cumulativePoints.map(\.cumulativeLoad)
        guides = Self.guideValues(for: cumulativeLoads, targetLoadPoints: targetLoadPoints)
        bounds = 0...max((guides + cumulativeLoads).max() ?? 1, 1)
    }

    private static func cumulativePoints(from points: [StrainChartPoint]) -> [WeeklyLinePoint] {
        var runningTotal = 0.0
        return occurredPoints(in: points).enumerated().map { index, point in
            let dailyLoad = point.loadPoints ?? 0
            runningTotal += dailyLoad
            return WeeklyLinePoint(
                id: point.id,
                index: index,
                label: point.label(for: "week"),
                dateLabel: point.weeklyDateLabel,
                dailyLoad: dailyLoad,
                cumulativeLoad: runningTotal
            )
        }
    }

    private static func occurredPoints(in points: [StrainChartPoint]) -> [StrainChartPoint] {
        let tomorrow = ScoreDateFormatters.startOfTomorrow()
        return points.filter { point in
            let date = point.date.flatMap(ScoreDateFormatters.date(fromDay:))
            return date.map { $0 < tomorrow } ?? true
        }
    }

    var body: some View {
        let selectedPoint = self.selectedPoint

        VStack(alignment: .leading, spacing: 14) {
            ScoreReadout(
                text: selectedPoint.map {
                    ScoreReadoutText(value: "\($0.dailyLoad.clean) load", detail: $0.dateLabel)
                },
                valueScale: 0.78,
                detailScale: 0.75,
                emptyText: "Tap a point to see its load."
            )

            GeometryReader { proxy in
                let plot = CGRect(
                    x: 0,
                    y: 26,
                    width: max(1, proxy.size.width - 50),
                    height: max(1, proxy.size.height - 60)
                )

                ZStack(alignment: .topLeading) {
                    WeeklyStrainLine(
                        loads: cumulativeLoads,
                        targetLoadPoints: targetLoadPoints,
                        guides: guides,
                        bounds: bounds,
                        plot: plot
                    )

                    if let selectedPoint {
                        ChartInspectionLine(
                            x: x(of: selectedPoint, in: plot),
                            top: plot.minY,
                            height: plot.height
                        )
                    }

                    ForEach(cumulativePoints) { point in
                        pointButton(for: point)
                            .position(
                                x: x(of: point, in: plot),
                                y: SharedChartGeometry.yPosition(
                                    value: point.cumulativeLoad,
                                    bounds: bounds,
                                    in: plot
                                )
                            )
                            .accessibilityLabel("\(point.label), \(point.dailyLoad.clean) load")
                    }

                    ForEach(cumulativePoints) { point in
                        Text(point.label)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(
                                point.id == selectedID ? HealthTheme.ink : HealthTheme.secondaryInk
                            )
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                            .position(x: x(of: point, in: plot), y: plot.maxY + 18)
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            selectPoint(atX: value.location.x, plotWidth: plot.width)
                        }
                )
            }
        }
    }

    private func x(of point: WeeklyLinePoint, in plot: CGRect) -> CGFloat {
        SharedChartGeometry.xPosition(index: point.index, count: cumulativePoints.count, in: plot)
    }

    private func pointButton(for point: WeeklyLinePoint) -> some View {
        let isSelected = point.id == selectedID
        let diameter: CGFloat = isSelected ? 14 : 10
        let isOverTarget = targetLoadPoints.map { point.cumulativeLoad > $0 } ?? false
        let tint = isOverTarget ? HealthTheme.color(for: .risk) : HealthTheme.strain

        return Button {
            selectedID = point.id
        } label: {
            Circle()
                .fill(isSelected ? tint : HealthTheme.card)
                .overlay {
                    Circle()
                        .stroke(tint, lineWidth: 2.5)
                }
                .frame(width: diameter, height: diameter)
                .frame(width: 32, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var selectedPoint: WeeklyLinePoint? {
        guard let selectedID else { return nil }
        return cumulativePoints.first { $0.id == selectedID }
    }

    private static func guideValues(for loads: [Double], targetLoadPoints: Double?) -> [Double] {
        let maxObserved = loads.max() ?? 0
        var values: [Double] = []
        if let targetLoadPoints, targetLoadPoints > 0 {
            values.append(targetLoadPoints)
            values.append(targetLoadPoints / 2)
            if maxObserved > targetLoadPoints {
                values.append(maxObserved)
            }
        } else if maxObserved > 0 {
            values.append(maxObserved)
            values.append(maxObserved / 2)
        }
        return Array(Set(values.map { round($0 * 10) / 10 }))
            .filter { $0 > 0 }
            .sorted(by: >)
    }

    private func selectPoint(atX x: CGFloat, plotWidth: CGFloat) {
        let count = cumulativePoints.count
        guard let index = SharedChartGeometry.nearestIndex(to: x, width: plotWidth, count: count) else {
            return
        }
        selectedID = cumulativePoints[index].id
    }
}

private struct WeeklyStrainLine: View {
    let loads: [Double]
    let targetLoadPoints: Double?
    let guides: [Double]
    let bounds: ClosedRange<Double>
    let plot: CGRect

    var body: some View {
        let line = MetricLineShape(values: loads, bounds: bounds, connectsGaps: true).path(in: plot)
        let lineStyle = StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round)

        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(HealthTheme.hairline)
                .frame(width: plot.width, height: 1)
                .offset(y: plot.maxY)
            ForEach(guides, id: \.self) { guide in
                guideLine(value: guide)
            }

            line.stroke(HealthTheme.strain, style: lineStyle)
            if let targetLoadPoints {
                line.stroke(HealthTheme.color(for: .risk), style: lineStyle)
                    .mask(alignment: .top) {
                        Rectangle()
                            .frame(width: plot.width + 20, height: max(y(for: targetLoadPoints), 0))
                            .offset(x: -10)
                    }
            }
        }
    }

    private func y(for load: Double) -> CGFloat {
        SharedChartGeometry.yPosition(value: load, bounds: bounds, in: plot)
    }

    private func guideLine(value: Double) -> some View {
        let y = y(for: value)
        let isTarget = targetLoadPoints.map { abs($0 - value) < 0.06 } ?? false
        return ZStack(alignment: .topLeading) {
            DashedChartLine(
                start: CGPoint(x: 0, y: y),
                end: CGPoint(x: plot.width, y: y),
                style: HealthTheme.ink.opacity(isTarget ? 0.28 : 0.12),
                lineWidth: isTarget ? 1.5 : 1,
                dash: [4, 5]
            )
            if isTarget {
                Text("Target")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(HealthTheme.secondaryInk)
                    .offset(y: y - 19)
            }
            Text(value.clean)
                .font(.system(.caption, design: .rounded, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(isTarget ? HealthTheme.ink : HealthTheme.secondaryInk)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(width: 44, alignment: .trailing)
                .offset(x: plot.width + 6, y: y - 8)
        }
    }
}

private struct WeeklyLinePoint: Identifiable {
    let id: String
    let index: Int
    let label: String
    let dateLabel: String
    let dailyLoad: Double
    let cumulativeLoad: Double
}

private struct ComponentStackBar: View {
    let items: [StrainComponentItem]
    @State private var selectedKey: String?

    private var selectedItem: StrainComponentItem? {
        items.first { $0.key == selectedKey } ?? items.max { $0.loadPoints < $1.loadPoints }
    }

    var body: some View {
        let selectedItem = self.selectedItem

        VStack(alignment: .leading, spacing: 14) {
            ScoreReadout(
                text: selectedItem.map {
                    ScoreReadoutText(value: "\($0.loadPoints.clean) load", detail: $0.label)
                },
                valueScale: 0.78,
                detailScale: 0.75,
                emptyText: "Tap a source to see its load."
            )

            GeometryReader { proxy in
                HStack(spacing: 3) {
                    ForEach(items) { item in
                        Button {
                            selectedKey = item.key
                        } label: {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(strainComponentStyle(for: item.key).color.gradient)
                                .overlay {
                                    if item.key == selectedItem?.key {
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .stroke(.primary.opacity(0.35), lineWidth: 2)
                                    }
                                }
                                .frame(width: max(6, proxy.size.width * CGFloat(item.share ?? 0)))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(item.label), \(item.loadPoints.clean) load")
                    }
                }
            }
            .frame(height: 32)

            HStack(spacing: 10) {
                ForEach(items) { item in
                    Button {
                        selectedKey = item.key
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(strainComponentStyle(for: item.key).color)
                                .frame(width: 7, height: 7)
                            Text(item.label)
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.65)
                        }
                        .foregroundStyle(item.key == selectedItem?.key ? .primary : .secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

private struct StrainComponentPanel: View {
    let items: [StrainComponentItem]

    var body: some View {
        ScoreSection(title: "Where It Came From", systemImage: "chart.pie.fill") {
            if items.isEmpty {
                Text("No strain load was detected for this timeframe.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 10) {
                    ForEach(items) { item in
                        let style = strainComponentStyle(for: item.key)
                        HStack {
                            Label(item.label, systemImage: style.systemImage)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(style.color)
                            Spacer()
                            Text("\(item.loadPoints.clean) load")
                                .font(.subheadline.weight(.bold))
                        }
                    }
                }
            }
        }
    }
}

private struct StrainTrainingContextPanel: View {
    let context: StrainTrainingContext

    var body: some View {
        ScoreSection(title: "Training context", systemImage: "waveform.path.ecg") {
            MetricSummaryRows(rows: [
                ("Total load", context.totalLoadPoints?.clean),
                ("Average daily load", context.averageDailyLoad?.clean),
                ("Weekly target", context.latestTargetLoadPoints?.clean)
            ])
        }
    }
}

private struct StrainContributorsPanel: View {
    let workouts: [WorkoutSummary]
    let timeframe: StrainTimeframe
    let client: DashboardAPIClient
    @State private var selectedGroup: WorkoutContributorGroup?

    private var shouldAggregate: Bool {
        timeframe == .month || timeframe == .year
    }

    private var groups: [WorkoutContributorGroup] {
        Dictionary(grouping: workouts, by: \.summaryDisplayName).map { label, items in
            let total = items.reduce(0) { $0 + ($1.strainLoadPoints ?? 0) }
            let first = items[0]
            return WorkoutContributorGroup(
                id: label,
                label: label,
                strainLoadPoints: total,
                iconName: first.summaryIconName,
                tint: first.summaryTint,
                workouts: items.sorted {
                    ($0.startTime ?? "") > ($1.startTime ?? "")
                }
            )
        }
        .sorted {
            if $0.strainLoadPoints == $1.strainLoadPoints {
                return $0.label < $1.label
            }
            return $0.strainLoadPoints > $1.strainLoadPoints
        }
    }

    var body: some View {
        ScoreSection(title: "Contributors", systemImage: "figure.run") {
            if workouts.isEmpty {
                Text("No workouts were found for this \(timeframe.rawValue). Daily activity can still contribute to Strain.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if shouldAggregate {
                VStack(spacing: 10) {
                    ForEach(groups) { group in
                        Button {
                            selectedGroup = group
                        } label: {
                            WorkoutContributorGroupRow(group: group)
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                VStack(spacing: 10) {
                    ForEach(workouts) { workout in
                        NavigationLink(value: AppRoute.workout(workout.id)) {
                            WorkoutSummaryRow(workout: workout, presentation: .compact)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .sheet(item: $selectedGroup) { group in
            WorkoutContributorGroupSheet(group: group, client: client)
        }
    }
}

private struct WorkoutContributorGroup: Identifiable {
    let id: String
    let label: String
    let strainLoadPoints: Double
    let iconName: String
    let tint: Color
    let workouts: [WorkoutSummary]
}

private struct WorkoutContributorGroupRow: View {
    let group: WorkoutContributorGroup

    var body: some View {
        let workoutCount = group.workouts.count

        HStack(spacing: 12) {
            Image(systemName: group.iconName)
                .font(.headline)
                .foregroundStyle(group.tint)
                .frame(width: 30, height: 30)
                .background(group.tint.opacity(0.13), in: Circle())

            VStack(alignment: .leading, spacing: 4) {
                Text(group.label)
                    .font(.subheadline.weight(.bold))
                    .lineLimit(1)
                Text("\(workoutCount) \(workoutCount == 1 ? "workout" : "workouts")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 10)

            VStack(alignment: .trailing, spacing: 0) {
                Text(group.strainLoadPoints.clean)
                    .font(.title3.weight(.bold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                Text("strain")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }
}

private struct WorkoutContributorGroupSheet: View {
    let group: WorkoutContributorGroup
    let client: DashboardAPIClient
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(group.workouts) { workout in
                        NavigationLink(value: AppRoute.workout(workout.id)) {
                            WorkoutSummaryRow(workout: workout, presentation: .compact)
                                .padding(14)
                                .frame(maxWidth: .infinity)
                                .background(HealthTheme.track, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(18)
            }
            .background(HealthTheme.page)
            .navigationTitle(group.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(group.strainLoadPoints.clean)
                            .font(.headline.weight(.bold))
                            .monospacedDigit()
                        Text("strain")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationDestination(for: AppRoute.self) { route in
                switch route {
                case .workout(let workoutID):
                    WorkoutDetailView(workoutID: workoutID, client: client)
                case .metric(let metric):
                    PlaceholderDetailView(
                        title: metric,
                        systemImage: "chart.line.uptrend.xyaxis",
                        message: "This dashboard detail screen is reserved for trends, baselines, and explanations."
                    )
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private func strainComponentStyle(for key: String) -> ScoreComponentStyle {
    switch key {
    case "workouts": return (.orange, "figure.run")
    case "general_activity": return (.teal, "figure.walk")
    case "cardio_load": return (.orange, "heart.fill")
    case "daily_activity_load": return (.teal, "shoeprints.fill")
    case "muscular_load": return (.purple, "dumbbell.fill")
    case "source_zone_load": return (.blue, "waveform.path.ecg")
    default: return (.gray, "circle.fill")
    }
}

private extension StrainChartPoint {
    var chartValue: Double {
        averageWeeklyLoad ?? loadPoints ?? totalLoadPoints ?? 0
    }

    func readoutValue(for timeframe: String) -> Double {
        timeframe == "year" ? totalLoadPoints ?? chartValue : chartValue
    }

    func readoutLabel(for timeframe: String) -> String {
        if timeframe == "year", let monthStartDate {
            return ScoreDateFormatters.monthReadoutLabel(from: monthStartDate)
        }
        if let weekStartDate {
            return "Week of \(ScoreDateFormatters.shortDateLabel(from: weekStartDate))"
        }
        return date.map(ScoreDateFormatters.weeklySelectedDateLabel) ?? "--"
    }

    func label(for timeframe: String) -> String {
        if timeframe == "year", let monthStartDate {
            return ScoreDateFormatters.monthLabel(from: monthStartDate)
        }
        if let weekStartDate {
            return ScoreDateFormatters.shortDateLabel(from: weekStartDate)
        }
        return date.map(ScoreDateFormatters.weekdayLabel) ?? "--"
    }

    var weeklyDateLabel: String {
        date.map(ScoreDateFormatters.weeklySelectedDateLabel) ?? ""
    }
}

#Preview {
    NavigationStack {
        StrainDetailView(client: DashboardAPIClient())
    }
}
