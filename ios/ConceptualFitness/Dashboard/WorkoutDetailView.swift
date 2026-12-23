import SwiftUI
import OSLog

struct WorkoutDetailView: View {
    let workoutID: String
    let client: DashboardAPIClient

    @StateObject private var fitnessStore: FitnessStore
    @State private var loadState: AsyncLoadState<WorkoutDetail>
    @State private var showEditor = false
    @State private var isPreparingAction = false
    @State private var actionMessage: String?

    private let logger = Logger(subsystem: "ConceptualFitness", category: "WorkoutDetail")

    init(workoutID: String, client: DashboardAPIClient) {
        self.workoutID = workoutID
        self.client = client
        _loadState = State(initialValue: Self.cachedState(workoutID: workoutID, client: client))
        let authStore = client.authStore ?? AuthStore(baseURL: client.baseURL, session: client.session)
        _fitnessStore = StateObject(wrappedValue: FitnessStore(authStore: authStore, userID: client.userID ?? "preview"))
    }

    var body: some View {
        ZStack {
            AppBackground()

            ScrollView {
                content
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                    .padding(.bottom, 32)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("Workout")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: workoutID) {
            await load()
        }
        .refreshable {
            await Task { await load() }.value
        }
        .fullScreenCover(isPresented: $showEditor, onDismiss: {
            Task { await load() }
        }) {
            WorkoutEditorView(store: fitnessStore)
        }
        .alert("Workout unavailable", isPresented: actionAlertPresented) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionMessage ?? "Try again.")
        }
    }

    @ViewBuilder
    private var content: some View {
        switch loadState {
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.top, 80)
        case .failed(let message):
            DetailErrorPanel(title: "Could not load workout", message: message) {
                Task { await load() }
            }
        case .loaded(let detail):
            VStack(alignment: .leading, spacing: 18) {
                WorkoutDetailHeader(detail: detail)
                WorkoutSummaryMetricsPanel(detail: detail)
                WorkoutHeartRatePanel(detail: detail)
                WorkoutZonesPanel(detail: detail)
                if detail.showsStrengthSection {
                    WorkoutStrengthDetailSection(
                        detail: detail,
                        isPreparingAction: isPreparingAction,
                        onRetry: { Task { await load() } },
                        onEdit: { prepareEditor(for: detail, repeating: false) },
                        onRepeat: { prepareEditor(for: detail, repeating: true) }
                    )
                }
            }
        }
    }

    private var actionAlertPresented: Binding<Bool> {
        Binding(
            get: { actionMessage != nil },
            set: { if !$0 { actionMessage = nil } }
        )
    }

    private static func cachedState(workoutID: String, client: DashboardAPIClient) -> AsyncLoadState<WorkoutDetail> {
        client.cachedWorkoutDetail(id: workoutID).map(AsyncLoadState.loaded) ?? .loading
    }

    private var showsRequestedWorkout: Bool {
        if case .loaded(let detail) = loadState { return detail.id == workoutID }
        return false
    }

    @MainActor
    private func load() async {
        let requestedID = workoutID
        if !showsRequestedWorkout {
            loadState = Self.cachedState(workoutID: requestedID, client: client)
        }
        do {
            let detail = try await client.loadWorkoutDetail(id: requestedID)
            guard !Task.isCancelled else { return }
            loadState = .loaded(detail)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            logger.error("Workout detail request failed: \(String(describing: type(of: error)), privacy: .public)")
            loadState = .failed("The backend was unavailable at \(client.baseURL.absoluteString).")
        }
    }

    private func prepareEditor(for detail: WorkoutDetail, repeating: Bool) {
        guard let workout = detail.strengthSession else {
            actionMessage = "Structured workout details are unavailable. Try refreshing this workout."
            return
        }
        guard fitnessStore.draft == nil else {
            actionMessage = "Finish or discard your current workout before \(repeating ? "repeating" : "editing") this one."
            return
        }

        isPreparingAction = true
        Task {
            if repeating {
                await fitnessStore.repeatWorkout(workout)
            } else {
                await fitnessStore.editWorkout(workout)
            }
            isPreparingAction = false
            if fitnessStore.draft != nil {
                showEditor = true
            } else {
                logger.error("Workout \(repeating ? "repeat" : "edit") request failed")
                actionMessage = fitnessStore.syncMessage ?? "This workout could not be opened. Try again."
            }
        }
    }
}

private struct WorkoutStrengthDetailSection: View {
    @Environment(\.profileUnits) private var units
    let detail: WorkoutDetail
    let isPreparingAction: Bool
    let onRetry: () -> Void
    let onEdit: () -> Void
    let onRepeat: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch detail.sessionStructureStatus {
            case "available":
                if let session = detail.strengthSession {
                    availableContent(session)
                } else {
                    unavailableContent(
                        title: "Strength details unavailable",
                        message: "The recorded exercises could not be loaded.",
                        symbol: "exclamationmark.triangle"
                    )
                }
            case "pending":
                unavailableContent(
                    title: "Strength details are still syncing",
                    message: "The workout is here. Its exercises and sets will appear after syncing finishes.",
                    symbol: "arrow.triangle.2.circlepath"
                )
            default:
                unavailableContent(
                    title: "No strength details recorded",
                    message: "This workout does not include structured exercises or sets.",
                    symbol: "dumbbell"
                )
            }
        }
        .paddedPanel()
    }

    private func availableContent(_ session: FitnessWorkout) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            WorkoutPanelHeader(title: "Strength session", detail: session.strengthSummary(units: units))

            if let sessionRPE = session.sessionRPE {
                Label("Effort \(sessionRPE.clean) out of 10", systemImage: "gauge.with.dots.needle.33percent")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            WorkoutNotes(text: session.notes, font: .subheadline)

            VStack(spacing: 12) {
                ForEach(session.exercises) { exercise in
                    WorkoutStrengthExerciseCard(exercise: exercise)
                }
            }

            HStack(spacing: 12) {
                Button(action: onEdit) {
                    Label("Edit", systemImage: "pencil")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button(action: onRepeat) {
                    Label("Repeat", systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(HealthTheme.color(for: .activity))
            }
            .disabled(isPreparingAction)
            .overlay {
                if isPreparingAction { ProgressView() }
            }
        }
    }

    private func unavailableContent(title: String, message: String, symbol: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.title2.weight(.semibold))
                .foregroundStyle(HealthTheme.color(for: .activity))
            Text(title)
                .font(.headline)
                .multilineTextAlignment(.center)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Check again", action: onRetry)
                .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }
}

private struct WorkoutStrengthExerciseCard: View {
    let exercise: FitnessWorkoutExercise

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            WorkoutPanelHeader(
                title: exercise.name,
                detail: "\(exercise.completedSetCount)/\(exercise.plannedSetCount) sets",
                titleFont: .subheadline.weight(.bold)
            )

            WorkoutNotes(text: exercise.notes, font: .caption)

            VStack(spacing: 8) {
                ForEach(Array(exercise.sets.enumerated()), id: \.element.id) { index, set in
                    WorkoutStrengthSetRow(number: index + 1, set: set, isUnilateral: exercise.isUnilateral)
                }
            }
        }
        .padding(14)
        .background(HealthTheme.track, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

private struct WorkoutStrengthSetRow: View {
    @Environment(\.profileUnits) private var units
    let number: Int
    let set: FitnessWorkoutSet
    let isUnilateral: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(set.badge(number: number))
                .font(.caption.weight(.bold))
                .frame(width: 32, height: 32)
                .background(.secondary.opacity(0.10), in: Circle())

            VStack(alignment: .leading, spacing: 3) {
                Text(set.recordedValues(isUnilateral: isUnilateral, units: units))
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                WorkoutNotes(text: set.notes, font: .caption)
            }

            Spacer(minLength: 4)

            if set.status != "completed" {
                Text(set.status.displayTitle)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Set \(number), \(set.recordedValues(isUnilateral: isUnilateral, units: units)), \(set.status.displayTitle)")
    }
}

private struct WorkoutNotes: View {
    let text: String?
    let font: Font

    var body: some View {
        if let text, !text.isEmpty {
            Text(text)
                .font(font)
                .foregroundStyle(.secondary)
        }
    }
}

private struct WorkoutPanelHeader: View {
    let title: String
    let detail: String
    var titleFont: Font = .headline
    var shrinksDetail = false

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(titleFont)
            Spacer()
            Text(detail)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(shrinksDetail ? 1 : nil)
                .minimumScaleFactor(shrinksDetail ? 0.7 : 1)
        }
    }
}

private struct WorkoutDetailHeader: View {
    let detail: WorkoutDetail

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: detail.presentation.symbolName)
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 58, height: 58)
                .background(detail.presentation.activityAccent.gradient, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

            VStack(alignment: .leading, spacing: 6) {
                Text(detail.summaryDisplayName)
                    .font(.title2.weight(.bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                Group {
                    Text(detail.workoutDateLine)
                        .font(.subheadline.weight(.semibold))
                    Text(detail.durationRangeLine)
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            }

            Spacer(minLength: 8)

            if let intensity = detail.presentation.intensityLabel {
                StatusPill(title: intensity, color: detail.presentation.strainAccent)
            }
        }
        .paddedPanel()
    }
}

private struct WorkoutSummaryMetricsPanel: View {
    @Environment(\.profileUnits) private var units
    let detail: WorkoutDetail

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 2)

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Workout summary")
                .font(.headline)

            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(detail.summaryTiles(units: units)) { tile in
                    WorkoutMetricTile(tile: tile)
                }
            }
        }
        .paddedPanel()
    }
}

private struct WorkoutMetricTile: View {
    let tile: WorkoutMetricTileData

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: tile.systemImage)
                .font(.headline)
                .foregroundStyle(tile.tint)

            VStack(alignment: .leading, spacing: 3) {
                Text(tile.value)
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                Text(tile.title)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 112, alignment: .leading)
        .background(HealthTheme.track, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct WorkoutHeartRatePanel: View {
    let detail: WorkoutDetail

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            WorkoutPanelHeader(title: "Heart Rate", detail: detail.heartRateSampleText)

            HStack(spacing: 16) {
                WorkoutHeartRateStat(label: "Avg", value: detail.heartRate?.averageBPM)
                WorkoutHeartRateStat(label: "Min", value: detail.heartRate?.minBPM)
                WorkoutHeartRateStat(label: "Max", value: detail.heartRate?.maxBPM)
            }

            if detail.plottableHeartRateSamples.isEmpty {
                Text("No heart-rate samples were found for this workout.")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 150, alignment: .center)
            } else {
                HeartRatePlotInspector(
                    plot: detail.heartRatePlot, lineWidth: 3, topPadding: 14, bandOpacity: 0.1, separatesBands: true
                ) { point in
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(point.value.clean)
                            .font(.subheadline.weight(.bold))
                            .monospacedDigit()
                        Text("bpm")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(height: 210)
            }
        }
        .paddedPanel()
    }
}

private struct WorkoutHeartRateStat: View {
    let label: String
    let value: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value?.clean ?? "--")
                    .font(.title3.weight(.bold))
                    .monospacedDigit()
                if value != nil {
                    Text("bpm")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct WorkoutZonesPanel: View {
    let detail: WorkoutDetail

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            WorkoutPanelHeader(title: "Heart Rate Zones", detail: detail.zoneSourceText, shrinksDetail: true)
            HeartRateZoneBreakdown(
                zones: detail.heartRateZones,
                emptyMessage: "No zone data was found for this workout.",
                title: \.zoneDisplayTitle,
                threshold: \.thresholdText,
                duration: { durationText(seconds: $0) }
            )
        }
        .paddedPanel()
    }
}

private struct WorkoutMetricTileData: Identifiable {
    let title: String
    let value: String
    let systemImage: String
    let tint: Color

    var id: String { title }
}

private extension WorkoutDetail {
    var presentation: WorkoutPresentation {
        WorkoutPresentationFactory.make(type: workoutType, intensity: intensity, strainLoadPoints: strainLoadPoints)
    }

    var summaryDisplayName: String {
        strengthSession?.title ?? presentation.displayName
    }

    var workoutDateLine: String {
        startDate.map(DashboardFormatters.shortDate.string) ?? date ?? "Recent workout"
    }

    var durationRangeLine: String {
        let range = [startDate, endDate]
            .compactMap { $0.map(DashboardFormatters.workoutTime.string) }
            .joined(separator: "-")
        let duration = durationText(seconds: durationSeconds)
        return range.isEmpty ? duration : "\(range)  \(duration)"
    }

    var showsStrengthSection: Bool {
        strengthSession != nil || presentation.family == .strength
    }

    var startDate: Date? {
        DashboardFormatters.parseBackendDateTime(startTime)
    }

    var endDate: Date? {
        DashboardFormatters.parseBackendDateTime(endTime)
    }

    func summaryTiles(units: ProfileUnits) -> [WorkoutMetricTileData] {
        let distance = distanceMeters.map {
            WorkoutMetricTileData(
                title: "Distance",
                value: units.distanceText($0),
                systemImage: "point.topleft.down.curvedto.point.bottomright.up",
                tint: .mint
            )
        }
        let calories = activeCalories.map {
            WorkoutMetricTileData(title: "Active calories", value: "\($0.clean) kcal", systemImage: "flame.fill", tint: .orange)
        }
        let strain = strainLoadPoints.map {
            WorkoutMetricTileData(title: "Strain load", value: $0.clean, systemImage: "bolt.heart.fill", tint: .red)
        }
        let averageHeartRate = heartRate?.averageBPM.map {
            WorkoutMetricTileData(title: "Average HR", value: "\($0.clean) bpm", systemImage: "heart.fill", tint: .red)
        }
        let duration = WorkoutMetricTileData(
            title: "Duration", value: durationText(seconds: durationSeconds), systemImage: "clock.fill", tint: .blue
        )
        return [duration, distance, calories, strain ?? averageHeartRate].compactMap(\.self)
    }

    var plottableHeartRateSamples: [WorkoutHeartRateSample] {
        heartRateSamples.filter { $0.value != nil }
    }

    var heartRatePlot: HeartRatePlot {
        let points = heartRatePlotPoints
        let bounds = heartRateBounds(for: points)
        return HeartRatePlot(
            points: points,
            bounds: bounds,
            bands: thresholdZoneBands(bounds: bounds) ?? HeartRateZoneBand.equalBands(in: bounds)
        )
    }

    private func heartRateBounds(for points: [HeartRatePlotPoint]) -> ClosedRange<Double> {
        let recorded = points.isEmpty ? [0, 1] : points.map(\.value)
        let values = recorded + zoneThresholdValues
        let lower = values.min() ?? 0
        let upper = values.max() ?? 1
        let margin: Double = upper - lower < 10 ? 5 : 8
        return max(0, lower - margin)...(upper + margin)
    }

    private var heartRatePlotPoints: [HeartRatePlotPoint] {
        let samples = plottableHeartRateSamples
        guard !samples.isEmpty else { return [] }
        let parsedDates = samples.map { DashboardFormatters.parseBackendDateTime($0.observedAt) }
        let start = startDate ?? parsedDates.compactMap(\.self).first
        let end = endDate ?? parsedDates.compactMap(\.self).last
        let duration = max(1, (end?.timeIntervalSince(start ?? end ?? Date()) ?? Double(samples.count - 1)))

        return samples.enumerated().compactMap { index, sample in
            guard let value = sample.value else { return nil }
            let sampleDate = parsedDates[index]
            let progress: Double
            if let sampleDate, let start {
                progress = min(1, max(0, sampleDate.timeIntervalSince(start) / duration))
            } else if samples.count > 1 {
                progress = Double(index) / Double(samples.count - 1)
            } else {
                progress = 0.5
            }
            return HeartRatePlotPoint(index: index, date: sampleDate, value: value, progress: progress)
        }
    }

    var zoneThresholdValues: [Double] {
        heartRateZones.flatMap { zone in
            (zone.thresholds ?? [:]).values.flatMap { threshold in
                [threshold.minBPM, threshold.maxBPM].compactMap(\.self)
            }
        }
    }

    func thresholdZoneBands(bounds: ClosedRange<Double>) -> [HeartRateZoneBand]? {
        guard let thresholds = heartRateZones.compactMap(\.thresholds).first else { return nil }
        let bands = heartRateZoneNames.compactMap { zone -> HeartRateZoneBand? in
            guard let threshold = thresholds[zone] else { return nil }
            let lower = threshold.minBPM ?? bounds.lowerBound
            let upper = threshold.maxBPM ?? bounds.upperBound
            guard upper > lower else { return nil }
            return HeartRateZoneBand(
                zone: zone,
                lowerBound: max(bounds.lowerBound, lower),
                upperBound: min(bounds.upperBound, upper)
            )
        }
        return bands.count == heartRateZoneNames.count ? bands : nil
    }

    var heartRateSampleText: String {
        let count = heartRate?.sampleCount ?? heartRateSamples.count
        return "\(count) \(count == 1 ? "sample" : "samples")"
    }

    var zoneSourceText: String {
        switch zoneSource {
        case "provider_workout_summary": return "Provider zones"
        case "time_in_heart_rate_zone": return "Time-in-zone data"
        case "heart_rate_reserve_inferred": return "Estimated zones"
        case "missing": return "No zone data"
        case .some(let value): return value.displayTitle
        case .none: return "Unknown"
        }
    }
}

private extension WorkoutHeartRateZone {
    var zoneDisplayTitle: String {
        switch zone {
        case "zone_1": return "Zone 1 Easy"
        case "zone_2": return "Zone 2 Aerobic"
        case "zone_3": return "Zone 3 Hard"
        case "zone_4": return "Zone 4 Peak"
        default: return zone.displayTitle
        }
    }

    var thresholdText: String? {
        guard let threshold = thresholds?[zone] else { return nil }
        switch (threshold.minBPM, threshold.maxBPM) {
        case (.some(let min), .some(let max)):
            return "\(min.clean)-\(max.clean) bpm"
        case (.some(let min), .none):
            return "\(min.clean)+ bpm"
        case (.none, .some(let max)):
            return "Up to \(max.clean) bpm"
        default:
            return nil
        }
    }
}

private func durationText(seconds: Int?) -> String {
    seconds.map { DashboardFormatters.hoursAndMinutes(seconds: $0) } ?? "--"
}

private extension FitnessWorkout {
    func strengthSummary(units: ProfileUnits) -> String {
        var values = [
            "\(summary.exerciseCount) \(summary.exerciseCount == 1 ? "exercise" : "exercises")",
            "\(summary.completedSetCount) \(summary.completedSetCount == 1 ? "set" : "sets")",
        ]
        if summary.volumeKG > 0 {
            values.append(units.massText(summary.volumeKG))
        }
        return values.joined(separator: " · ")
    }
}

private extension FitnessWorkoutSet {
    func badge(number: Int) -> String {
        switch setType {
        case "warmup": return "W"
        case "drop": return "D"
        default: return "\(number)"
        }
    }

    func recordedValues(isUnilateral: Bool, units: ProfileUnits) -> String {
        let load = (loadPerImplement ?? loadValue)
            .map { units.massText(loadUnit == "lb" || loadUnit == "lbs" ? $0 * 0.45359237 : $0) }
        let effort: String?
        if let reps {
            effort = load.map { "\($0) × \(reps)" } ?? "\(reps) reps\(isUnilateral ? "/side" : "")"
        } else {
            effort = load
        }
        let values = [
            effort,
            durationSeconds.map { durationText(seconds: $0) },
            distanceMeters.map { units.distanceText($0) },
            assistanceKG.map { "\(units.massText($0)) assistance" },
            addedLoadKG.map { "+\(units.massText($0))" },
            rir.map { "RIR \($0.clean)" }
        ].compactMap(\.self)
        return values.isEmpty ? "No values recorded" : values.joined(separator: " · ")
    }
}

#Preview("Workout detail") {
    ScrollView {
        VStack(alignment: .leading, spacing: 18) {
            WorkoutDetailHeader(detail: .sample)
            WorkoutSummaryMetricsPanel(detail: .sample)
            WorkoutHeartRatePanel(detail: .sample)
            WorkoutZonesPanel(detail: .sample)
        }
        .padding(20)
    }
    .background(AppBackground())
}

private extension WorkoutDetail {
    static let sample = WorkoutDetail(
        id: "sample-workout",
        workoutType: "run",
        startTime: "2026-06-19T08:00:00Z",
        endTime: "2026-06-19T08:40:00Z",
        date: "2026-06-19",
        durationSeconds: 2400,
        distanceMeters: 5000,
        activeCalories: 420,
        heartRate: HeartRateSummary(averageBPM: 144, minBPM: 96, maxBPM: 178, sampleCount: 9),
        heartRateZones: zip(heartRateZoneNames, [300, 1200, 600, 300]).map { zone, seconds in
            WorkoutHeartRateZone(
                zone: zone,
                seconds: seconds,
                minutes: Double(seconds) / 60,
                source: "provider_workout_summary",
                sourceZones: [],
                thresholds: nil,
                maxHeartRate: nil,
                maxHeartRateSource: nil,
                restingHeartRate: nil
            )
        },
        zoneSource: "provider_workout_summary",
        intensity: "moderate",
        strainLoadPoints: 32.4,
        heartRateSamples: [96, 122, 138, 151, 162, 178, 161, 148, 132].enumerated().map { index, value in
            WorkoutHeartRateSample(
                observedAt: String(format: "2026-06-19T08:%02d:00Z", index * 5),
                value: value,
                unit: "bpm",
                sourcePlatform: "Google Health",
                sourceDevice: "Pixel Watch"
            )
        },
        sessionStructureStatus: "unavailable",
        strengthSession: nil,
        provenance: nil
    )
}
