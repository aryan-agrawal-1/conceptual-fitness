import SwiftUI

struct WeatherStatusChip: View {
    let title: String
    let systemImage: String
    let color: Color
    @Binding var isPresented: Bool

    var body: some View {
        Button {
            isPresented = true
        } label: {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(color)
                .frame(width: 38, height: 38)
                .glassControlSurface(cornerRadius: 19)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show current location")
        .alert("Your location", isPresented: $isPresented) {
            Button("Done", role: .cancel) {}
        } message: {
            Text(title)
        }
    }
}

struct DailyBriefCard: View {
    let data: DashboardData
    var isSyncing = false
    var isStale = false

    var body: some View {
        let status = self.status
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center) {
                Text(data.dateContext == .yesterday ? "Yesterday's scores" : "Daily status")
                    .font(.headline)
                    .foregroundStyle(.primary.opacity(0.86))

                Spacer()

                Text(status.title)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(status.color.forText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(status.color.opacity(0.12), in: Capsule())
                    .background(HealthTheme.card.opacity(0.7), in: Capsule())
            }

            AdaptiveStack(alignment: .top, spacing: 12, largeSpacing: 16) {
                ScoreRingView(item: .readiness(from: data.snapshot))
                ScoreRingView(item: .sleep(from: data.snapshot))
                ScoreRingView(item: .strain(from: data.snapshot))
            }

            if !isSyncing, let score = [data.snapshot.scores.readiness, data.snapshot.scores.sleep]
                .compactMap({ $0 }).first(where: { $0.value == nil }),
               let message = score.reasons?.compactMap(\.message).first {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .scenePanelSurface(cornerRadius: 26)
    }

    private var status: (title: String, color: Color) {
        let scores = data.snapshot.scores
        let pending = HealthTheme.ink.opacity(0.72)
        if isSyncing { return ("Syncing", pending) }
        if isStale { return ("Out of date", pending) }
        if scores.readiness?.reasons?.contains(where: { $0.code == "readiness_calibrating" }) == true {
            return ("Calibrating", pending)
        }
        let values = [scores.readiness?.value, scores.sleep?.value].compactMap(\.self)
        guard let lowest = values.min() else { return ("No data yet", pending) }
        if values.count == 1 { return ("Partial data", pending) }
        if lowest >= 85 { return ("Excellent", HealthTheme.color(for: .positive)) }
        if lowest >= 70 { return ("Good", HealthTheme.color(for: .positive)) }
        if lowest < 55 { return ("Low", HealthTheme.color(for: .caution)) }
        return ("Steady", HealthTheme.color(for: .stable))
    }
}

struct DailyBriefSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 16) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle()
                        .fill(.white.opacity(0.34))
                        .frame(width: 86, height: 86)
                }
            }

            RoundedRectangle(cornerRadius: 8)
                .fill(.white.opacity(0.34))
                .frame(height: 42)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .scenePanelSurface(cornerRadius: 26)
        .redacted(reason: .placeholder)
    }
}

struct ScoreRingItem {
    let title: String
    let valueText: String
    let progress: Double
    let color: Color
    let routeMetric: String

    static func strain(from snapshot: DashboardSnapshot) -> ScoreRingItem {
        let current = snapshot.strainTarget?.progressLoadPoints ?? snapshot.scores.strain?.value
        let target = snapshot.strainTarget?.targetLoadPoints
        let ratio = target.flatMap { target in
            target > 0 ? (current ?? 0) / target : nil
        } ?? snapshot.strainTarget?.progressRatio
        let percentage = (ratio ?? 0) * 100
        return ScoreRingItem(
            title: "Strain",
            valueText: ratio != nil && percentage.isFinite ? "\(Int(percentage.rounded()))%" : "--",
            progress: min(max(ratio ?? 0, 0), 2),
            color: HealthTheme.color(for: .strain),
            routeMetric: "strain"
        )
    }

    static func readiness(from snapshot: DashboardSnapshot) -> ScoreRingItem {
        score(snapshot.scores.readiness, title: "Readiness", domain: .readiness, routeMetric: "readiness")
    }

    static func sleep(from snapshot: DashboardSnapshot) -> ScoreRingItem {
        score(snapshot.scores.sleep, title: "Sleep", domain: .sleep, routeMetric: "sleep")
    }

    private static func score(
        _ score: DailyScore?,
        title: String,
        domain: HealthMetricDomain,
        routeMetric: String
    ) -> ScoreRingItem {
        ScoreRingItem(
            title: title,
            valueText: score?.value.map { "\(Int($0.rounded()))" } ?? "--",
            progress: (score?.value ?? 0) / 100,
            color: HealthTheme.color(for: domain),
            routeMetric: routeMetric
        )
    }
}

struct ScoreRingView: View {
    let item: ScoreRingItem
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationLink(value: AppRoute.metric(item.routeMetric)) {
            if typeSize.isAccessibilitySize { row } else { ring }
        }
        .buttonStyle(.plain)
    }

    private var row: some View {
        HStack(spacing: 14) {
            CircularProgressMetric(
                progress: item.progress,
                tint: item.color,
                lineWidth: 7,
                accessibilityLabel: ""
            ) { EmptyView() }
                .frame(width: 44, height: 44)
            Text(item.title)
                .font(.body.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            Spacer(minLength: 8)
            Text(item.valueText)
                .font(.system(.title2, design: .rounded, weight: .bold))
                .monospacedDigit()
                .lineLimit(1)
                .layoutPriority(1)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(item.title), \(item.valueText)")
    }

    private var ring: some View {
        CircularProgressMetric(
            progress: item.progress,
            tint: item.color,
            lineWidth: 9,
            accessibilityLabel: "\(item.title), \(item.valueText)"
        ) {
            VStack(spacing: 0) {
                Text(item.valueText)
                    .scaledNumberFont(20, relativeTo: .title3)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                Text(item.title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                    .padding(.horizontal, 10)
            }
        }
        .frame(width: 86, height: 86)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

struct RecentWorkoutsSection: View {
    let workouts: [WorkoutSummary]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recent workouts")
                .font(.system(.title3, design: .rounded, weight: .bold))

            if workouts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No recent workouts")
                        .font(.headline)
                    Text("Workouts from the last 30 days will appear here after sync.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .paddedPanel(16)
            } else {
                ForEach(workouts.prefix(3)) { workout in
                    NavigationLink(value: AppRoute.workout(workout.id)) {
                        WorkoutSummaryRow(workout: workout, isCard: true)
                            .padding(14)
                            .frame(maxWidth: .infinity)
                            .panelSurface(cornerRadius: 20)
                    }
                    .buttonStyle(.pressScale)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct WorkoutSummaryRow: View {
    @Environment(\.profileUnits) private var units
    let workout: WorkoutSummary
    var isCard = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let isLarge = typeSize.isAccessibilitySize
        AdaptiveStack(spacing: isCard ? 14 : 12, stacksFrom: .accessibility3) {
            icon

            VStack(alignment: .leading, spacing: isCard ? 5 : 4) {
                Text(workout.summaryDisplayName)
                    .font(isCard ? .headline : .subheadline.weight(.bold))
                    .lineLimit(isLarge ? 2 : 1)
                Text(workout.summarySubtitle(units: units))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(isLarge ? 3 : 1)
                    .minimumScaleFactor(0.75)
            }

            Spacer(minLength: typeSize >= .accessibility3 ? 0 : 10)

            if let strain = workout.strainLoadPoints?.clean {
                metric(strain, caption: "strain")
                    .accessibilityLabel("\(strain) strain")
            } else {
                metric(workout.summaryDurationText, caption: "duration")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var icon: some View {
        let style = workout.presentation
        let symbol = Image(systemName: style.family.symbolName).foregroundStyle(style.family.accent)
        if isCard {
            ZStack(alignment: .bottomTrailing) {
                symbol
                    .font(.system(size: 24, weight: .semibold))
                    .frame(width: 48, height: 48)
                    .background(style.family.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                Circle()
                    .fill(style.strainAccent)
                    .frame(width: 9, height: 9)
                    .overlay(Circle().stroke(.white.opacity(0.72), lineWidth: 1))
                    .offset(x: -5, y: -5)
            }
        } else {
            symbol
                .font(.headline)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(width: 30, height: 30)
                .background(style.family.accent.opacity(0.13), in: Circle())
        }
    }

    private func metric(_ value: String, caption: String) -> some View {
        VStack(alignment: typeSize >= .accessibility3 ? .leading : .trailing, spacing: 0) {
            Text(value)
                .font(.title3.weight(.bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.72)
            Text(caption)
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
        }
    }
}

struct HealthMetricsSection: View {
    let items: [MetricCardItem]

    @Environment(\.dynamicTypeSize) private var typeSize

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 12), count: typeSize.isAccessibilitySize ? 1 : 2)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Health metrics")
                .font(.system(.title3, design: .rounded, weight: .bold))

            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(items) { item in
                    NavigationLink(value: AppRoute.metric(item.metricKey)) {
                        MetricCard(item: item)
                    }
                    .buttonStyle(.pressScale)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MetricCard: View {
    let item: MetricCardItem
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                content
            } else {
                content.aspectRatio(1, contentMode: .fit)
            }
        }
        .panelSurface(cornerRadius: 22)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(item.title), \(item.valueText) \(item.unitText), \(item.status)")
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 7) {
                Image(systemName: item.systemImage)
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(item.tint)
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(HealthTheme.secondaryInk)
                    .lineLimit(1)
                    .minimumScaleFactor(0.74)
            }

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(item.valueText)
                    .scaledNumberFont(26, relativeTo: .title)
                    .monospacedDigit()
                    .foregroundStyle(HealthTheme.ink)
                if !item.unitText.isEmpty {
                    Text(item.unitText)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(HealthTheme.secondaryInk)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.64)

            WeekMetricChart(points: item.weekPoints, drawsBars: item.drawsBars, tint: item.tint)
                .frame(height: typeSize.isAccessibilitySize ? 80 : nil)
                .padding(.top, 2)
                .padding(.bottom, 6)

            Text(item.status)
                .font(.caption.weight(.semibold))
                .foregroundStyle(item.statusColor.forText)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MetricCardItem: Identifiable {
    let id = UUID()
    let metricKey: String
    let title: String
    let valueText: String
    let unitText: String
    let status: String
    let systemImage: String
    let tint: Color
    let statusColor: Color
    let drawsBars: Bool
    let weekPoints: [BaselineMetricChartPoint]

    static func items(from data: DashboardData, units: ProfileUnits = .metric) -> [MetricCardItem] {
        let metrics = data.snapshot.metrics
        let fallbackValues: [(key: String, value: Double?)] = [
            ("heart_rate_variability", metrics?.heartRateVariability),
            ("resting_heart_rate", metrics?.restingHeartRate),
            ("heart_rate", nil),
            ("skin_temperature_variation", nil),
            ("oxygen_saturation", metrics?.oxygenSaturation),
            ("respiratory_rate", metrics?.respiratoryRate),
            ("vo2_max", nil),
            ("sleep", metrics?.sleepMinutes.map(Double.init)),
            ("steps", metrics?.steps.map(Double.init)),
            ("total_calories", metrics?.totalCalories),
            ("distance", metrics?.distanceMeters)
        ]
        return fallbackValues.map { key, fallbackValue in
            let summary = data.metricSummaries[key]
            let value = summary?.current?.value ?? fallbackValue
            return item(key, value: value, quality: summary?.dataQuality ?? metrics?.dataQuality, summary: summary, units: units)
        }
    }

    private static func item(
        _ key: String,
        value: Double?,
        quality: String?,
        summary: MetricDashboardSummary?,
        units: ProfileUnits
    ) -> MetricCardItem {
        let presentation = HealthMetricPresentation.presentation(for: key)
        let text = value.map { displayText(key: key, value: $0, unit: presentation.unit, units: units) }
        let status = Self.status(value: value, quality: quality, summary: summary, higherIsBetter: presentation.higherIsBetter)
        return MetricCardItem(
            metricKey: key,
            title: presentation.title,
            valueText: text?.value ?? "--",
            unitText: text?.unit ?? "",
            status: status.title,
            systemImage: presentation.systemImage,
            tint: presentation.tint,
            statusColor: HealthTheme.color(for: status.tone),
            drawsBars: presentation.drawsBars,
            weekPoints: summary?.weekPoints ?? []
        )
    }

    private static func displayText(
        key: String,
        value: Double,
        unit: String,
        units: ProfileUnits
    ) -> (value: String, unit: String) {
        switch key {
        case "steps":
            return ("\(Int(value.rounded()))", "")
        case "sleep":
            return (DashboardFormatters.hoursAndMinutes(Int(value.rounded())), "")
        case "distance":
            let parts = units.distanceText(value).split(separator: " ", maxSplits: 1).map(String.init)
            return (parts.first ?? "--", parts.count > 1 ? parts[1] : "")
        case "skin_temperature_variation":
            return (units.temperatureVariationText(value) ?? "--", units.temperatureSymbol)
        default:
            return (value.clean, unit)
        }
    }

    private static func status(
        value: Double?,
        quality: String?,
        summary: MetricDashboardSummary?,
        higherIsBetter: Bool?
    ) -> (title: String, tone: HealthStatusTone) {
        guard value != nil else { return ("No data yet", .missing) }
        switch summary?.baseline?.comparison {
        case "normal":
            return ("Within baseline", .stable)
        case "below":
            return higherIsBetter == false ? ("Below baseline", .positive) : ("Lower than baseline", .caution)
        case "above":
            return higherIsBetter == false ? ("Elevated vs baseline", .caution) : ("Above baseline", .positive)
        default:
            break
        }
        if let direction = summary?.trend?.direction, direction != "unknown" {
            return (direction == "flat" ? "Stable trend" : "\(direction.displayTitle) trend", .stable)
        }
        return (quality?.displayTitle ?? "Synced", .stable)
    }
}

extension WorkoutSummary {
    var presentation: WorkoutPresentation {
        WorkoutPresentation(type: workoutType, intensity: intensity, strainLoadPoints: strainLoadPoints)
    }

    func summarySubtitle(units: ProfileUnits) -> String {
        let start = DashboardFormatters.parseBackendDateTime(startTime).map(DashboardFormatters.workoutTime.string) ?? date ?? "Recent"
        let distance = distanceMeters.map { units.distanceText($0) }
        return [start, distance, summaryDurationText].compactMap(\.self).joined(separator: "  ")
    }

    var summaryDurationText: String {
        durationSeconds.map { DashboardFormatters.hoursAndMinutes(seconds: $0, minimumMinutes: 1) } ?? "--"
    }

    var summaryDisplayName: String {
        guard let title, !title.isEmpty else { return presentation.displayName }
        let suffix = " Workout"
        return title.hasSuffix(suffix) && title.count > suffix.count ? String(title.dropLast(suffix.count)) : title
    }
}

extension Double {
    var clean: String {
        if abs(self.rounded() - self) < 0.05 {
            return "\(Int(self.rounded()))"
        }
        return String(format: "%.1f", self)
    }
}

#Preview("Daily brief") {
    DailyBriefCard(data: .sample)
        .padding()
        .background(WeatherBackgroundView(weather: .fallback))
}

#Preview("Metric grid") {
    ScrollView {
        HealthMetricsSection(items: MetricCardItem.items(from: .sample))
            .padding()
    }
    .background(AppBackground())
}
