import Foundation
import SwiftUI

/// The workout in progress is saved in one file, so every screen has to change it through the same store.
@MainActor
final class SharedFitnessStore: ObservableObject {
    private let authStore: AuthStore
    private let userID: String
    private(set) lazy var store = FitnessStore(authStore: authStore, userID: userID, restoringOverview: true)

    init(authStore: AuthStore, userID: String) {
        self.authStore = authStore
        self.userID = userID
    }
}

@MainActor
final class FitnessStore: ObservableObject {
    enum LoadState: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    enum DraftStatus {
        case saved
        case syncing
        case waiting
    }

    @Published private(set) var overview: FitnessOverview?
    @Published var draft: LocalWorkoutDraft?
    @Published private(set) var loadState: LoadState = .idle
    @Published private(set) var isSyncing = false
    @Published private var syncFailed = false
    @Published private(set) var syncMessage: String?
    @Published private(set) var matchSuggestions: [FitnessMatchSuggestion] = []
    @Published private(set) var previousSets: [String: [FitnessWorkoutSet]] = [:]

    let client: FitnessAPIClient
    private let persistenceURL: URL?
    private var syncTask: Task<Void, Never>?
    private var uploadTask: Task<Void, Never>?
    private var completionTask: Task<Void, Error>?
    private var latestLoad = 0
    private var removedDrafts = 0
    private var requestedPreviousSets: Set<String> = []

    init(authStore: AuthStore, userID: String, restoringOverview: Bool = false) {
        client = FitnessAPIClient(authStore: authStore, userID: userID)
        persistenceURL = Self.persistenceURL(userID: userID)
        draft = Self.loadDraft(from: persistenceURL)
        syncFailed = draft != nil && draft?.isSynced != true
        if restoringOverview {
            overview = client.cachedOverview()?.withRoutinesDue(on: Date())
            showMatches(client.cachedMatchSuggestions() ?? [])
        }
    }

    var draftStatus: DraftStatus {
        if isSyncing { return .syncing }
        if draft?.isSynced == true { return .saved }
        return syncFailed ? .waiting : .syncing
    }

    var isAwaitingOverview: Bool {
        overview == nil && (loadState == .idle || loadState == .loading)
    }

    var sourceRoutine: FitnessRoutine? {
        guard let routineID = draft?.routineID else { return nil }
        return overview?.routines.first { $0.id == routineID }
    }

    func load() async {
        guard loadState != .loading else { return }
        loadState = .loading
        latestLoad += 1
        let currentLoad = latestLoad
        let draftsRemovedBefore = removedDrafts
        async let matches = client.loadMatchSuggestions()
        do {
            let response = try await client.loadOverview()
            guard currentLoad == latestLoad else { return }
            if overview != response { overview = response }
            if draft == nil, removedDrafts == draftsRemovedBefore, let active = response.activeWorkout {
                draft = LocalWorkoutDraft(workout: active)
                persist()
            }
            loadState = .loaded
            let loadedMatches = (try? await matches) ?? []
            guard currentLoad == latestLoad else { return }
            showMatches(loadedMatches)
            if draft?.pendingCompletion == true {
                await retryPendingCompletion()
            } else if draft?.isSynced != true {
                scheduleSync()
            }
            await loadPreviousSets()
        } catch {
            guard currentLoad == latestLoad else { return }
            loadState = overview == nil ? .failed("Fitness is offline. Your workout draft is still available.") : .loaded
        }
    }

    func refresh() async {
        loadState = .idle
        await load()
    }

    @discardableResult
    func startWorkout(at date: Date = Date(), retrospective: Bool = false) -> Bool {
        guard draft == nil else { return false }
        draft = LocalWorkoutDraft(startTime: date, retrospective: retrospective)
        persist()
        if !retrospective { scheduleSync() }
        return true
    }

    func startRoutine(_ routine: FitnessRoutine) async -> Bool {
        guard canOpenDraft() else { return false }
        var local = LocalWorkoutDraft(startTime: Date())
        local.routineID = routine.id
        local.title = routine.name
        local.exercises = routine.exercises.map(LocalWorkoutExercise.init)
        draft = local
        persist()
        Task { await loadPreviousSets() }
        // Saving, finishing and discarding all wait for the upload, so none can run before the server's id is known.
        let started = local
        let task = Task { await requestStart(of: routine, as: started) }
        uploadTask = task
        await task.value
        return draft?.clientID == started.clientID
    }

    private func requestStart(of routine: FitnessRoutine, as started: LocalWorkoutDraft) async {
        isSyncing = true
        defer {
            uploadTask = nil
            isSyncing = completionTask != nil
        }
        do {
            let remote = try await client.startRoutine(id: routine.id, clientID: started.clientID)
            guard var current = draft, current.clientID == started.clientID else { return }
            let isUnedited = current == started
            if isUnedited, !remote.exercises.isEmpty {
                current.exercises = remote.exercises.map(LocalWorkoutExercise.init)
            }
            current.isSynced = isUnedited
            current.serverID = remote.id
            current.revision = remote.revision
            draft = current
            syncFailed = false
            syncMessage = nil
            persist()
        } catch {
            syncFailed = true
            syncMessage = "Saved offline — it will sync when the backend is available."
        }
    }

    func loadPreviousSets() async {
        guard let draft, overview?.recentWorkouts.isEmpty == false else { return }
        let wanted = Set(draft.exercises.compactMap(\.catalogID))
            .subtracting(previousSets.keys)
            .subtracting(requestedPreviousSets)
        guard !wanted.isEmpty else { return }
        requestedPreviousSets.formUnion(wanted)
        defer { requestedPreviousSets.subtract(wanted) }
        guard let found = try? await client.loadPreviousSets(
            exerciseIDs: wanted.sorted(),
            excludingWorkoutID: draft.serverID
        ), !found.isEmpty else { return }
        previousSets.merge(found) { current, _ in current }
    }

    func prepareExerciseDetails() async {
        await BodyMap.load()
        guard client.cachedDefaultExercises() == nil else { return }
        _ = try? await client.searchExercises(query: "")
    }

    func repeatWorkout(_ workout: FitnessWorkout) async -> Bool {
        guard canOpenDraft() else { return false }
        do {
            let detail = try await client.loadWorkout(id: workout.id)
            guard canOpenDraft() else { return false }
            var repeated = LocalWorkoutDraft(startTime: Date())
            repeated.title = detail.customTitle
            repeated.exercises = detail.exercises.map { exercise in
                var copy = LocalWorkoutExercise(workoutExercise: exercise)
                for index in copy.sets.indices { copy.sets[index].isCompleted = false }
                return copy
            }
            draft = repeated
            persist()
            scheduleSync()
            Task { await loadPreviousSets() }
            return true
        } catch {
            syncMessage = "Couldn’t load that workout to repeat."
            return false
        }
    }

    func editWorkout(_ workout: FitnessWorkout) async -> Bool {
        guard canOpenDraft() else { return false }
        do {
            let detail = try await client.loadWorkout(id: workout.id)
            guard canOpenDraft() else { return false }
            draft = LocalWorkoutDraft(workout: detail)
            persist()
            Task { await loadPreviousSets() }
            return true
        } catch {
            syncMessage = "Couldn’t open that workout for editing."
            return false
        }
    }

    func takeMessage() -> String? {
        defer { syncMessage = nil }
        return syncMessage
    }

    private func canOpenDraft() -> Bool {
        guard draft != nil else { return true }
        syncMessage = "Finish or discard your current workout first."
        return false
    }

    func merge(_ suggestion: FitnessMatchSuggestion) async {
        do {
            _ = try await client.mergeWorkouts(
                targetID: suggestion.targetWorkout.id,
                candidateID: suggestion.candidate.workout.id
            )
            await refresh()
        } catch {
            syncMessage = "Those workouts could not be combined."
        }
    }

    func keepSeparate(_ suggestion: FitnessMatchSuggestion) async {
        do {
            try await client.rejectMatch(
                targetID: suggestion.targetWorkout.id,
                candidateID: suggestion.candidate.workout.id
            )
            matchSuggestions.removeAll { $0.id == suggestion.id }
            if let matches = try? await client.loadMatchSuggestions() { showMatches(matches) }
        } catch {
            syncMessage = "The match choice could not be saved."
        }
    }

    func addExercise(_ exercise: FitnessExercise) {
        updateDraft { draft in
            var workoutExercise = LocalWorkoutExercise(exercise: exercise)
            if draft.isEditingExistingWorkout {
                workoutExercise.sets[0].isCompleted = true
                workoutExercise.sets[0].completedAt = draft.endTime ?? draft.startTime
            }
            draft.exercises.append(workoutExercise)
        }
    }

    func addSet(to exerciseID: UUID) {
        let completedAt = draft?.isEditingExistingWorkout == true ? draft?.endTime ?? draft?.startTime : nil
        updateExercise(exerciseID) { exercise in
            var next = exercise.sets.last ?? LocalWorkoutSet()
            next.id = UUID()
            next.isCompleted = completedAt != nil
            next.completedAt = completedAt
            exercise.sets.append(next)
        }
    }

    func removeSet(_ setID: UUID, from exerciseID: UUID) {
        updateExercise(exerciseID) { exercise in
            guard exercise.sets.count > 1 else { return }
            exercise.sets.removeAll { $0.id == setID }
        }
    }

    func removeExercise(_ exerciseID: UUID) {
        updateDraft { draft in
            draft.exercises.removeAll { $0.id == exerciseID }
        }
    }

    func updateExercise(_ exerciseID: UUID, _ change: (inout LocalWorkoutExercise) -> Void) {
        updateDraft { draft in
            guard let index = draft.exercises.firstIndex(where: { $0.id == exerciseID }) else { return }
            change(&draft.exercises[index])
        }
    }

    func updateDraft(_ change: (inout LocalWorkoutDraft) -> Void) {
        guard var value = draft else { return }
        change(&value)
        value.isSynced = false
        draft = value
        persist()
        if !value.isRetrospective {
            scheduleSync()
        }
    }

    subscript(exerciseID: UUID, setID: UUID, field: WritableKeyPath<LocalWorkoutSet, String>) -> String {
        get { (draftSet(setID, in: exerciseID) ?? LocalWorkoutSet())[keyPath: field] }
        set { updateSet(setID, in: exerciseID) { $0[keyPath: field] = newValue } }
    }

    subscript(completed exerciseID: UUID, setID: UUID) -> Bool {
        get { draftSet(setID, in: exerciseID)?.isCompleted ?? false }
        set {
            updateSet(setID, in: exerciseID) {
                $0.isCompleted = newValue
                $0.completedAt = newValue ? Date() : nil
            }
        }
    }

    private func draftSet(_ setID: UUID, in exerciseID: UUID) -> LocalWorkoutSet? {
        draft?.exercises.first { $0.id == exerciseID }?.sets.first { $0.id == setID }
    }

    private func updateSet(_ setID: UUID, in exerciseID: UUID, _ change: (inout LocalWorkoutSet) -> Void) {
        updateExercise(exerciseID) { exercise in
            guard let index = exercise.sets.firstIndex(where: { $0.id == setID }) else { return }
            change(&exercise.sets[index])
        }
    }

    func syncNow() async {
        while let uploadTask { await uploadTask.value }
        guard !Task.isCancelled,
              let current = draft,
              !current.pendingCompletion,
              !current.isRetrospective else { return }
        let task = Task { await upload(current) }
        uploadTask = task
        await task.value
    }

    private func upload(_ submitted: LocalWorkoutDraft) async {
        isSyncing = true
        defer {
            uploadTask = nil
            isSyncing = completionTask != nil
        }
        do {
            let remote = try await client.saveWorkout(submitted, completed: false)
            guard var current = draft, current.clientID == submitted.clientID else { return }
            current.isSynced = current == submitted
            current.serverID = remote.id
            current.revision = remote.revision
            draft = current
            syncFailed = false
            syncMessage = nil
            persist()
        } catch {
            syncFailed = true
            syncMessage = "Saved on this device — waiting to sync."
        }
    }

    func finish(
        saveRoutineName: String?,
        weekdays: [Int],
        updateSourceRoutine: Bool = false
    ) async throws {
        if let completionTask { return try await completionTask.value }
        guard var current = draft else { return }
        syncTask?.cancel()
        current.endTime = current.endTime ?? Date()
        current.pendingCompletion = true
        current.isSynced = false
        current.routineChoices = WorkoutRoutineChoices(
            newRoutineName: saveRoutineName,
            weekdays: weekdays,
            updatesSourceRoutine: updateSourceRoutine
        )
        draft = current
        persist()
        isSyncing = true
        let task = Task { try await complete() }
        completionTask = task
        try await task.value
    }

    private func complete() async throws {
        defer {
            completionTask = nil
            isSyncing = false
        }
        await uploadTask?.value
        guard var current = draft else { return }
        let choices = current.routineChoices ?? WorkoutRoutineChoices()
        do {
            var remote = try await client.saveWorkout(current, completed: true)
            if current.serverID == nil, remote.status == "active" {
                current.serverID = remote.id
                current.revision = remote.revision
                remote = try await client.saveWorkout(current, completed: true)
            }
            var secondaryWarning: String?
            if choices.updatesSourceRoutine, let routine = sourceRoutine {
                do {
                    _ = try await client.updateRoutine(routine, from: current)
                } catch {
                    secondaryWarning = "Workout saved, but the routine could not be updated."
                }
            }
            if let name = choices.newRoutineName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                do {
                    _ = try await client.saveRoutine(from: remote.id, name: name, weekdays: choices.weekdays)
                } catch {
                    secondaryWarning = "Workout saved, but the new routine could not be created."
                }
            }
            removeDraft()
            syncMessage = secondaryWarning
            overview = overview?.including(remote)
            Task { await refresh() }
        } catch {
            syncFailed = true
            syncMessage = "Completion is saved on this device and will retry later."
            throw error
        }
    }

    func discardDraft() async -> Bool {
        syncTask?.cancel()
        await uploadTask?.value
        // The server may have joined a past workout to one from a watch, so deleting it could delete that too.
        if let draft, !draft.isRetrospective, let serverID = draft.serverID {
            do {
                try await client.deleteWorkout(id: serverID)
            } catch {
                syncFailed = true
                syncMessage = "Couldn’t discard while offline. The draft is still safe on this device."
                return false
            }
        }
        removeDraft()
        syncMessage = nil
        return true
    }

    private func removeDraft() {
        draft = nil
        syncFailed = false
        removedDrafts += 1
        persist()
    }

    private func retryPendingCompletion() async {
        let choices = draft?.routineChoices ?? WorkoutRoutineChoices()
        try? await finish(
            saveRoutineName: choices.newRoutineName,
            weekdays: choices.weekdays,
            updateSourceRoutine: choices.updatesSourceRoutine
        )
    }

    private func showMatches(_ workoutMatches: [FitnessWorkoutMatches]) {
        var seen: Set<String> = []
        let suggestions = workoutMatches.flatMap { entry -> [FitnessMatchSuggestion] in
            guard let workout = overview?.recentWorkouts.first(where: { $0.id == entry.workoutID }) else { return [] }
            return entry.matches
                .filter { $0.confidence == "medium" }
                .map { FitnessMatchSuggestion(targetWorkout: workout, candidate: $0) }
        }.filter { seen.insert($0.id).inserted }
        if suggestions != matchSuggestions { matchSuggestions = suggestions }
    }

    private func scheduleSync() {
        syncTask?.cancel()
        syncTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            await self?.syncNow()
        }
    }

    private func persist() {
        guard let persistenceURL else { return }
        if let draft {
            guard let data = try? JSONEncoder().encode(draft) else { return }
            try? data.write(to: persistenceURL, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: persistenceURL)
        }
    }

    private static func persistenceURL(userID: String) -> URL? {
        guard let directory = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else { return nil }
        let fitnessDirectory = directory.appending(path: "FitnessDrafts", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: fitnessDirectory, withIntermediateDirectories: true)
        return fitnessDirectory.appending(path: "\(userID).json")
    }

    private static func loadDraft(from url: URL?) -> LocalWorkoutDraft? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        guard var draft = try? JSONDecoder().decode(LocalWorkoutDraft.self, from: data) else { return nil }
        draft.editorID = draft.editorID ?? UUID().uuidString.lowercased()
        return draft
    }
}
