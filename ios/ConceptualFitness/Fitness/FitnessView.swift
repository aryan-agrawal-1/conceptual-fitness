import SwiftUI

struct FitnessView: View {
    @EnvironmentObject private var sharedStore: SharedFitnessStore
    let authStore: AuthStore
    let userID: String

    var body: some View {
        FitnessHomeView(store: sharedStore.store, authStore: authStore, userID: userID)
    }
}

private struct FitnessHomeView: View {
    @ObservedObject var store: FitnessStore
    @StateObject private var weekStore: FitnessWeekStore
    @State private var showEditor = false
    @State private var showPastWorkout = false
    @State private var sceneBehindStatusBar = true
    @Environment(\.profileUnits) private var units
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme

    private static let sectionSpacing: CGFloat = 28

    init(store: FitnessStore, authStore: AuthStore, userID: String) {
        self.store = store
        _weekStore = StateObject(wrappedValue: FitnessWeekStore(authStore: authStore, userID: userID))
    }

    /// How far up the scene ends when the clock turns dark. The dark Start button follows the scene, so the clock
    /// stays white until that has passed too.
    private var clockSwitchHeight: CGFloat { store.draft == nil ? -25 : 45 }

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 10) {
                        FitnessHero(week: weekStore.week)
                            .padding(.bottom, -18)
                            .onGeometryChange(for: Bool.self) { [clockSwitchHeight] in
                                $0.frame(in: .global).maxY > clockSwitchHeight
                            } action: { sceneBehindStatusBar = $0 }
                        if let draft = store.draft {
                            resumeCard(draft)
                        } else {
                            startActions
                        }
                        if let message = store.syncMessage {
                            syncBanner(message)
                        }
                    }
                    matchSection
                    routineSection
                    recentSection
                }
                .padding(.horizontal, FitnessHero.sideInset)
                .padding(.bottom, 32)
            }
            .refreshable {
                async let week: Void = weekStore.load()
                await store.refresh()
                await week
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        // Going back to nil leaves the status bar white, so the scheme is always named.
        .toolbarColorScheme(sceneBehindStatusBar ? .dark : colorScheme, for: .navigationBar)
        .task {
            await store.load()
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-OpenWorkoutEditor"), store.draft != nil {
                showEditor = true
            }
            #endif
        }
        .task { await weekStore.load() }
        .onChange(of: showEditor) { _, isShowing in
            if !isShowing { Task { await weekStore.load() } }
        }
        .fullScreenCover(isPresented: $showEditor) {
            WorkoutEditorView(store: store)
        }
        .sheet(isPresented: $showPastWorkout) {
            PastWorkoutSheet { date, duration in
                guard store.startWorkout(at: date, retrospective: true) else { return }
                store.updateDraft { draft in
                    draft.endTime = date.addingTimeInterval(duration)
                }
                showEditor = true
            }
        }
    }

    private func resumeCard(_ draft: LocalWorkoutDraft) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(draft.isEditingExistingWorkout ? "Editing workout" : "Workout in progress")
                        .secondaryInk(.footnote.weight(.semibold))
                    Text(draft.displayTitle)
                        .font(.system(.title3, design: .rounded, weight: .bold))
                    Text(resumeSummary(draft))
                        .secondaryInk(.subheadline)
                }
                Spacer()
                if !draft.isRetrospective {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Text(elapsed(from: draft.startTime, to: context.date))
                            .font(.system(.headline, design: .rounded, weight: .bold))
                            .monospacedDigit()
                    }
                }
            }
            Button {
                showEditor = true
            } label: {
                PrimaryActionLabel(title: draft.isEditingExistingWorkout ? "Continue editing" : "Resume workout")
            }
            .buttonStyle(.pressScale)
        }
        .padding(18)
        .panelSurface(cornerRadius: 24)
        .accessibilityElement(children: .contain)
    }

    private var startActions: some View {
        VStack(spacing: 10) {
            Button {
                if store.startWorkout() {
                    showEditor = true
                }
            } label: {
                PrimaryActionLabel(title: "Start workout")
            }
            .buttonStyle(.pressScale)
            .accessibilityHint("Opens an empty live strength workout")

            AdaptiveStack(spacing: 10, largeSpacing: 10) {
                secondaryAction("Log past", symbol: "calendar.badge.plus") {
                    showPastWorkout = true
                }
                if let last = store.overview?.recentWorkouts.first {
                    secondaryAction("Repeat last", symbol: "arrow.counterclockwise") {
                        openEditor { await store.repeatWorkout(last) }
                    }
                }
            }
        }
    }

    private func openEditor(after prepare: @escaping () async -> Bool) {
        Task {
            if await prepare() { showEditor = true }
        }
    }

    private func secondaryAction(
        _ title: String, symbol: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(HealthTheme.ink)
                .frame(maxWidth: .infinity, minHeight: 48)
                .panelSurface(cornerRadius: 16)
        }
        .buttonStyle(.pressScale)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(.title3, design: .rounded, weight: .bold))
            .padding(.horizontal, 4)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private var matchSection: some View {
        if !store.matchSuggestions.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("Needs review")
                ForEach(store.matchSuggestions) { suggestion in
                    VStack(alignment: .leading, spacing: 13) {
                        Text("Possible duplicate workout")
                            .font(.headline)
                        Text("\(suggestion.targetWorkout.title) and \(suggestion.candidate.workout.title) overlap in time and may be the same activity.")
                            .secondaryInk(.subheadline)
                        HStack(spacing: 10) {
                            secondaryAction("Keep separate", symbol: "square.split.2x1") {
                                Task { await store.keepSeparate(suggestion) }
                            }
                            Button {
                                Task { await store.merge(suggestion) }
                            } label: {
                                Text("Combine")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(HealthTheme.inverseInk)
                                    .frame(maxWidth: .infinity, minHeight: 48)
                                    .background(HealthTheme.ink, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            }
                            .buttonStyle(.pressScale)
                        }
                    }
                    .padding(16)
                    .panelSurface(cornerRadius: 22)
                }
            }
            .padding(.top, Self.sectionSpacing)
        }
    }

    @ViewBuilder
    private var routineSection: some View {
        let routines = store.overview?.routines ?? []
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Saved workouts")
            if store.isAwaitingOverview {
                FitnessPlaceholder(height: 132)
            } else if routines.isEmpty {
                emptyNote("Finish a workout and save it as a routine to start it from here.")
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(routines.enumerated()), id: \.element.id) { index, routine in
                        if index > 0 { FitnessDivider(leading: 66) }
                        routineRow(routine)
                    }
                }
                .panelSurface(cornerRadius: 22)
            }
        }
        .padding(.top, Self.sectionSpacing)
    }

    private func emptyNote(_ text: String) -> some View {
        Text(text)
            .secondaryInk(.subheadline)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panelSurface(cornerRadius: 22)
    }

    private func rowIcon(_ symbol: String, tint: Color) -> some View {
        Image(systemName: symbol)
            .font(.body.weight(.semibold))
            .foregroundStyle(tint)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .frame(width: 40, height: 40)
            .background(tint.opacity(0.14), in: Circle())
    }

    private func routineRow(_ routine: FitnessRoutine) -> some View {
        let isDue = store.overview?.dueRoutines.contains(where: { $0.id == routine.id }) == true
        let tint = HealthTheme.color(for: .recovery)
        return Button {
            openEditor { await store.startRoutine(routine) }
        } label: {
            HStack(spacing: 12) {
                rowIcon("dumbbell.fill", tint: tint)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(routine.name)
                            .font(.body.weight(.semibold))
                            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                        if isDue {
                            Text("Today")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(tint.forText)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                    Text(routineSummary(routine))
                        .secondaryInk(.subheadline)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                }
                Spacer(minLength: 8)
                Image(systemName: "play.fill")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(isDue ? HealthTheme.inverseInk : HealthTheme.ink)
                    .frame(width: 44, height: 44)
                    .choiceBackground(Circle(), isSelected: isDue, strokeOpacity: 0.14, lineWidth: 1)
            }
            .padding(.leading, 14)
            .padding(.trailing, 10)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressScale)
        .disabled(store.draft != nil)
        .opacity(store.draft == nil ? 1 : 0.5)
        .accessibilityLabel("Start \(routine.name)")
    }

    private func routineSummary(_ routine: FitnessRoutine) -> String {
        let exercises = FitnessNumber.counted(routine.exercises.count, "exercise")
        guard !routine.scheduledWeekdays.isEmpty else { return exercises }
        return "\(exercises) · \(weekdaySummary(routine.scheduledWeekdays))"
    }

    @ViewBuilder
    private var recentSection: some View {
        let recent = store.overview?.recentWorkouts ?? []
        sectionTitle("Recent")
            .padding(.top, Self.sectionSpacing)
        Group {
            if store.isAwaitingOverview {
                FitnessPlaceholder(height: 196)
            } else if case .failed(let message) = store.loadState, recent.isEmpty {
                ContentUnavailableView("Couldn’t load activities", systemImage: "wifi.slash", description: Text(message))
                    .frame(maxWidth: .infinity)
            } else if recent.isEmpty {
                emptyNote("Logged and wearable workouts appear here.")
            } else {
                ForEach(recentGroups(recent), id: \.workouts.last?.id) { group in
                    recentGroup(group.title, workouts: group.workouts)
                }
            }
        }
        .padding(.top, 10)
    }

    private func recentGroup(_ title: String, workouts: [FitnessWorkout]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle(title: title, top: 2)
            VStack(spacing: 0) {
                ForEach(Array(workouts.enumerated()), id: \.element.id) { index, workout in
                    if index > 0 { FitnessDivider(leading: 66) }
                    NavigationLink(value: AppRoute.workout(workout.id)) {
                        recentRow(workout)
                    }
                    .buttonStyle(.pressScale)
                    .contextMenu {
                        Button {
                            openEditor { await store.editWorkout(workout) }
                        } label: {
                            Label("Edit workout", systemImage: "pencil")
                        }
                        Button {
                            openEditor { await store.repeatWorkout(workout) }
                        } label: {
                            Label("Repeat workout", systemImage: "arrow.counterclockwise")
                        }
                    }
                }
            }
            .panelSurface(cornerRadius: 22)
        }
    }

    private func recentGroups(_ workouts: [FitnessWorkout]) -> [(title: String, workouts: [FitnessWorkout])] {
        var groups: [(title: String, workouts: [FitnessWorkout])] = []
        for workout in workouts {
            let title = dayTitle(workout.startTime)
            if groups.last?.title == title {
                groups[groups.count - 1].workouts.append(workout)
            } else {
                groups.append((title, [workout]))
            }
        }
        return groups
    }

    private func dayTitle(_ value: String) -> String {
        guard let date = DashboardFormatters.parseBackendDateTime(value) else { return value }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: .now)).day ?? 7
        return date.formatted(days < 7 ? .dateTime.weekday(.wide) : .dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }

    private func recentRow(_ workout: FitnessWorkout) -> some View {
        let presentation = WorkoutPresentation(
            type: workout.workoutType,
            intensity: nil,
            strainLoadPoints: nil
        )
        let extra = weekStore.week.workouts[workout.id]
        let isLarge = typeSize.isAccessibilitySize
        return AdaptiveStack(spacing: 12, stacksFrom: .accessibility3) {
            rowIcon(presentation.family.symbolName, tint: presentation.family.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(rowTitle(workout))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(HealthTheme.ink)
                    .lineLimit(isLarge ? 2 : 1)
                Text(recentSummary(workout, distanceMeters: extra?.distanceMeters))
                    .secondaryInk(.subheadline)
                    .lineLimit(isLarge ? 3 : 1)
                if workout.awaitingWearable {
                    Text("Waiting for wearable data")
                        .secondaryInk(.caption.weight(.medium))
                }
            }
            Spacer(minLength: typeSize >= .accessibility3 ? 0 : 8)
            if let strain = extra?.strain {
                VStack(alignment: typeSize >= .accessibility3 ? .leading : .trailing, spacing: 0) {
                    Text(strain.clean)
                        .scaledNumberFont(19, relativeTo: .title3)
                        .monospacedDigit()
                        .foregroundStyle(HealthTheme.ink)
                    Text("strain")
                        .secondaryInk(.caption)
                }
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func rowTitle(_ workout: FitnessWorkout) -> String {
        let suffix = " Workout"
        guard workout.title.hasSuffix(suffix), workout.title.count > suffix.count else { return workout.title }
        return String(workout.title.dropLast(suffix.count))
    }

    private func recentSummary(_ workout: FitnessWorkout, distanceMeters: Double?) -> String {
        var parts: [String] = []
        if let date = DashboardFormatters.parseBackendDateTime(workout.startTime) {
            parts.append(date.formatted(date: .omitted, time: .shortened))
        }
        parts.append(DashboardFormatters.hoursAndMinutes(seconds: workout.durationSeconds, minimumMinutes: 1))
        if workout.summary.completedSetCount > 0 {
            parts.append(FitnessNumber.counted(workout.summary.completedSetCount, "set"))
        } else if let distanceMeters, distanceMeters > 0 {
            parts.append(units.distanceText(distanceMeters))
        }
        return parts.joined(separator: " · ")
    }

    private func syncBanner(_ message: String) -> some View {
        Label(message, systemImage: "icloud.and.arrow.up")
            .secondaryInk(.caption)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(HealthTheme.track, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func resumeSummary(_ draft: LocalWorkoutDraft) -> String {
        if draft.isEditingExistingWorkout {
            return "From \(draft.startTime.formatted(date: .abbreviated, time: .shortened))"
        }
        return "\(draft.exercises.count) exercises · \(draft.completedSetCount) sets logged"
    }

    private func elapsed(from start: Date, to end: Date) -> String {
        DashboardFormatters.hoursAndMinutes(seconds: Int(end.timeIntervalSince(start)), minimumMinutes: 1)
    }

    private func weekdaySummary(_ weekdays: [Int]) -> String {
        let symbols = Calendar.current.shortWeekdaySymbols
        return weekdays.map { symbols[$0 % 7] }.joined(separator: ", ")
    }
}

@MainActor
private final class FitnessWeekStore: ObservableObject {
    @Published private(set) var week: FitnessWeek
    private let client: DashboardAPIClient

    init(authStore: AuthStore, userID: String) {
        client = DashboardAPIClient(authStore: authStore, userID: userID)
        week = FitnessWeek(detail: Self.latestDetailThisWeek(from: client))
    }

    func load() async {
        let detail: StrainDetail? = try? await client.loadDetail(.strain, date: Date(), timeframe: .week)
        guard let detail else { return }
        let loaded = FitnessWeek(detail: detail)
        if loaded != week { week = loaded }
    }

    private static func latestDetailThisWeek(from client: DashboardAPIClient) -> StrainDetail? {
        let calendar = ScoreDateFormatters.calendar
        let today = Date()
        let weekStart = calendar.dateInterval(of: .weekOfYear, for: today)?.start ?? today
        let daysElapsed = calendar.dateComponents([.day], from: weekStart, to: today).day ?? 0
        for daysAgo in 0...daysElapsed {
            guard let day = calendar.date(byAdding: .day, value: -daysAgo, to: today) else { continue }
            if let detail: StrainDetail = client.cachedDetail(.strain, date: day, timeframe: .week) { return detail }
        }
        return nil
    }
}

private struct PastWorkoutSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var startDate = Date().addingTimeInterval(-3600)
    @State private var durationMinutes = 60
    let onCreate: (Date, TimeInterval) -> Void

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                VStack(alignment: .leading, spacing: 12) {
                    VStack(spacing: 0) {
                        DatePicker("Started", selection: $startDate, in: ...Date())
                            .frame(minHeight: 54)
                        FitnessDivider()
                        Stepper("Duration: \(durationMinutes) min", value: $durationMinutes, in: 5...360, step: 5)
                            .frame(minHeight: 54)
                    }
                    .padding(.horizontal, 16)
                    .panelSurface(cornerRadius: 22)

                    Text("You’ll log sets in the usual editor, with the time fixed to this window.")
                        .secondaryInk(.footnote)
                        .padding(.horizontal, 4)

                    Spacer()

                    Button {
                        onCreate(startDate, TimeInterval(durationMinutes * 60))
                        dismiss()
                    } label: {
                        PrimaryActionLabel(title: "Continue")
                    }
                    .buttonStyle(.pressScale)
                }
                .padding(16)
                .tint(HealthTheme.ink)
            }
            .navigationTitle("Log past workout")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .tint(HealthTheme.ink)
                }
            }
        }
    }
}
