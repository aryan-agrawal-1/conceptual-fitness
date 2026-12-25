import Foundation

struct FitnessOverview: Decodable, Equatable {
    var activeWorkout: FitnessWorkout?
    var dueRoutines: [FitnessRoutine]
    let routines: [FitnessRoutine]
    var recentWorkouts: [FitnessWorkout]

    enum CodingKeys: String, CodingKey {
        case activeWorkout = "active_workout"
        case dueRoutines = "due_routines"
        case routines
        case recentWorkouts = "recent_workouts"
    }
}

extension FitnessOverview {
    func withRoutinesDue(on date: Date) -> FitnessOverview {
        let weekday = (Calendar(identifier: .gregorian).component(.weekday, from: date) + 5) % 7 + 1
        var copy = self
        copy.dueRoutines = routines.filter { $0.scheduledWeekdays.contains(weekday) }
        return copy
    }

    func including(_ completed: FitnessWorkout) -> FitnessOverview {
        let newestFirst = (recentWorkouts.filter { $0.id != completed.id } + [completed])
            .map { (workout: $0, start: FitnessDate.parse($0.startTime) ?? .distantPast) }
            .sorted { $0.start > $1.start }
            .map(\.workout)
        var copy = self
        copy.recentWorkouts = Array(newestFirst.prefix(20))
        if activeWorkout?.id == completed.id { copy.activeWorkout = nil }
        return copy
    }
}

struct FitnessWorkoutMatch: Decodable, Hashable {
    let confidence: String
    let score: Double
    let workout: FitnessWorkout
}

struct FitnessWorkoutMatches: Decodable {
    let workoutID: String
    let matches: [FitnessWorkoutMatch]

    enum CodingKeys: String, CodingKey {
        case workoutID = "workout_id"
        case matches
    }
}

struct FitnessMatchSuggestion: Identifiable, Hashable {
    var id: String { [targetWorkout.id, candidate.workout.id].sorted().joined(separator: "-") }
    let targetWorkout: FitnessWorkout
    let candidate: FitnessWorkoutMatch
}

struct FitnessExerciseMedia: Codable, Hashable {
    let role: String
    let type: String
    let url: String
    let source: String?
}

struct FitnessExercise: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let aliases: [String]
    let instructions: [String]
    let media: [FitnessExerciseMedia]
    let equipment: String?
    let category: String?
    let movementPattern: String?
    let primaryMuscles: [String]
    let secondaryMuscles: [String]
    let measurementSchema: String
    let isUnilateral: Bool
    let defaultRestSeconds: Int?
    let isCurated: Bool
    let isCustom: Bool
    let isFavorite: Bool
    let useCount: Int

    enum CodingKeys: String, CodingKey {
        case id, name, aliases, instructions, media, equipment, category
        case movementPattern = "movement_pattern"
        case primaryMuscles = "primary_muscles"
        case secondaryMuscles = "secondary_muscles"
        case measurementSchema = "measurement_schema"
        case isUnilateral = "is_unilateral"
        case defaultRestSeconds = "default_rest_seconds"
        case isCurated = "is_curated"
        case isCustom = "is_custom"
        case isFavorite = "is_favorite"
        case useCount = "use_count"
    }
}

struct FitnessExerciseOptions: Decodable {
    let equipment: [String]
    let muscles: [String]
}

struct FitnessRoutine: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let notes: String?
    let scheduledWeekdays: [Int]
    let isFavorite: Bool
    let lastPerformedAt: String?
    let exercises: [FitnessRoutineExercise]

    enum CodingKeys: String, CodingKey {
        case id, name, notes, exercises
        case scheduledWeekdays = "scheduled_weekdays"
        case isFavorite = "is_favorite"
        case lastPerformedAt = "last_performed_at"
    }
}

struct FitnessRoutineExercise: Codable, Identifiable, Hashable {
    let id: String
    let exerciseID: String?
    let name: String
    let measurementSchema: String
    let isUnilateral: Bool
    let equipment: String?
    let groupID: String?
    let targetSets: Int?
    let targetRepsMin: Int?
    let targetRepsMax: Int?
    let targetLoadValue: Double?
    let targetLoadUnit: String?
    let targetDurationSeconds: Int?
    let targetDistanceMeters: Double?
    let targetRIR: Double?
    let restSeconds: Int?
    let notes: String?

    enum CodingKeys: String, CodingKey {
        case id, name, equipment, notes
        case exerciseID = "exercise_id"
        case measurementSchema = "measurement_schema"
        case isUnilateral = "is_unilateral"
        case groupID = "group_id"
        case targetSets = "target_sets"
        case targetRepsMin = "target_reps_min"
        case targetRepsMax = "target_reps_max"
        case targetLoadValue = "target_load_value"
        case targetLoadUnit = "target_load_unit"
        case targetDurationSeconds = "target_duration_seconds"
        case targetDistanceMeters = "target_distance_meters"
        case targetRIR = "target_rir"
        case restSeconds = "rest_seconds"
    }
}

struct FitnessWorkout: Codable, Identifiable, Hashable {
    let id: String
    let clientID: String?
    let routineID: String?
    let title: String
    let workoutType: String
    let status: String
    let origin: String
    let startTime: String
    let endTime: String?
    let date: String
    let durationSeconds: Int
    let timezone: String
    let notes: String?
    let sessionRPE: Double?
    let revision: Int
    let awaitingWearable: Bool
    let completedAt: String?
    let summary: FitnessWorkoutSummary
    let musclesTrained: [FitnessMuscleLoad]
    let sources: [FitnessWorkoutSource]
    let exercises: [FitnessWorkoutExercise]

    enum CodingKeys: String, CodingKey {
        case id, title, status, origin, date, timezone, notes, revision, summary, sources, exercises
        case clientID = "client_id"
        case routineID = "routine_id"
        case workoutType = "workout_type"
        case startTime = "start_time"
        case endTime = "end_time"
        case durationSeconds = "duration_seconds"
        case sessionRPE = "session_rpe"
        case awaitingWearable = "awaiting_wearable"
        case completedAt = "completed_at"
        case musclesTrained = "muscles_trained"
    }

    var customTitle: String? { title == Self.defaultTitle ? nil : title }

    static let defaultTitle = "Strength Workout"
}

struct FitnessWorkoutSummary: Codable, Hashable {
    let exerciseCount: Int
    let completedSetCount: Int
    let volumeKG: Double

    enum CodingKeys: String, CodingKey {
        case exerciseCount = "exercise_count"
        case completedSetCount = "completed_set_count"
        case volumeKG = "volume_kg"
    }
}

struct FitnessMuscleLoad: Codable, Hashable {
    let muscle: String
    let setEquivalents: Double

    enum CodingKeys: String, CodingKey {
        case muscle
        case setEquivalents = "set_equivalents"
    }
}

struct FitnessWorkoutSource: Codable, Hashable {
    let id: String
    let provider: String
    let sourceRecordID: String
    let sourcePlatform: String?
    let sourceDevice: String?
    let startTime: String?
    let endTime: String?

    enum CodingKeys: String, CodingKey {
        case id, provider
        case sourceRecordID = "source_record_id"
        case sourcePlatform = "source_platform"
        case sourceDevice = "source_device"
        case startTime = "start_time"
        case endTime = "end_time"
    }
}

struct FitnessWorkoutExercise: Codable, Identifiable, Hashable {
    let id: String
    let exerciseID: String?
    let name: String
    let measurementSchema: String
    let isUnilateral: Bool
    let equipment: String?
    let orderIndex: Int
    let groupID: String?
    let primaryMuscles: [String]
    let secondaryMuscles: [String]
    let restSeconds: Int?
    let notes: String?
    let sets: [FitnessWorkoutSet]
    let completedSetCount: Int
    let plannedSetCount: Int

    enum CodingKeys: String, CodingKey {
        case id, name, equipment, notes, sets
        case exerciseID = "exercise_id"
        case measurementSchema = "measurement_schema"
        case isUnilateral = "is_unilateral"
        case orderIndex = "order_index"
        case groupID = "group_id"
        case primaryMuscles = "primary_muscles"
        case secondaryMuscles = "secondary_muscles"
        case restSeconds = "rest_seconds"
        case completedSetCount = "completed_set_count"
        case plannedSetCount = "planned_set_count"
    }
}

struct FitnessWorkoutSet: Codable, Identifiable, Hashable {
    let id: String
    let orderIndex: Int
    let setType: String
    let status: String
    let dropGroupID: String?
    let reps: Int?
    let loadValue: Double?
    let loadUnit: String?
    let loadPerImplement: Double?
    let implementCount: Int?
    let sideCount: Int?
    let durationSeconds: Int?
    let distanceMeters: Double?
    let assistanceKG: Double?
    let addedLoadKG: Double?
    let rir: Double?
    let notes: String?
    let completedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, status, reps, rir, notes
        case orderIndex = "order_index"
        case setType = "set_type"
        case dropGroupID = "drop_group_id"
        case loadValue = "load_value"
        case loadUnit = "load_unit"
        case loadPerImplement = "load_per_implement"
        case implementCount = "implement_count"
        case sideCount = "side_count"
        case durationSeconds = "duration_seconds"
        case distanceMeters = "distance_meters"
        case assistanceKG = "assistance_kg"
        case addedLoadKG = "added_load_kg"
        case completedAt = "completed_at"
    }
}

struct LocalWorkoutDraft: Codable, Identifiable, Equatable {
    var id: String { clientID }
    var clientID = UUID().uuidString.lowercased()
    var serverID: String?
    var routineID: String?
    var revision = 1
    var title: String?
    var startTime: Date
    var endTime: Date?
    var isRetrospective: Bool
    var notes = ""
    var sessionRPE = ""
    var exercises: [LocalWorkoutExercise] = []
    var pendingCompletion = false
    var editingOriginalRevision: Int?
    var editorID: String? = UUID().uuidString.lowercased()
    var isSynced: Bool?
    var routineChoices: WorkoutRoutineChoices?

    var isEditingExistingWorkout: Bool {
        editingOriginalRevision != nil
    }

    var displayTitle: String {
        title ?? FitnessWorkout.defaultTitle
    }

    var completedSetCount: Int {
        exercises.reduce(0) { $0 + $1.sets.filter(\.isCompleted).count }
    }

    init(startTime: Date, retrospective: Bool = false) {
        self.startTime = startTime
        endTime = retrospective ? startTime.addingTimeInterval(60 * 60) : nil
        isRetrospective = retrospective
    }

    init(workout: FitnessWorkout) {
        let isCompleted = workout.status == "completed"
        clientID = workout.clientID ?? UUID().uuidString.lowercased()
        serverID = workout.id
        routineID = workout.routineID
        revision = workout.revision
        title = workout.customTitle
        startTime = FitnessDate.parse(workout.startTime) ?? Date()
        endTime = isCompleted ? FitnessDate.parse(workout.endTime) : nil
        isRetrospective = isCompleted
        notes = workout.notes ?? ""
        sessionRPE = workout.sessionRPE.map(FitnessNumber.string) ?? ""
        exercises = workout.exercises.map(LocalWorkoutExercise.init)
        editingOriginalRevision = isCompleted ? workout.revision : nil
        isSynced = true
    }
}

struct WorkoutRoutineChoices: Codable, Equatable {
    var newRoutineName: String?
    var weekdays: [Int] = []
    var updatesSourceRoutine = false
}

struct LocalWorkoutExercise: Codable, Identifiable, Equatable {
    var id = UUID()
    var catalogID: String?
    var name: String
    var measurementSchema: String
    var isUnilateral: Bool?
    var equipment: String?
    /// How many weights the recorded sets used, when that can't be worked out from the equipment.
    var recordedImplementCount: Int?
    var groupID: String?
    var primaryMuscles: [String] = []
    var secondaryMuscles: [String] = []
    var restSeconds = 90
    var notes = ""
    var media: [FitnessExerciseMedia] = []
    var instructions: [String] = []
    var sets: [LocalWorkoutSet]

    init(exercise: FitnessExercise) {
        catalogID = exercise.id
        name = exercise.name
        measurementSchema = exercise.measurementSchema
        isUnilateral = exercise.isUnilateral
        equipment = exercise.equipment
        primaryMuscles = exercise.primaryMuscles
        secondaryMuscles = exercise.secondaryMuscles
        restSeconds = exercise.defaultRestSeconds ?? 90
        media = exercise.media
        instructions = exercise.instructions
        sets = [LocalWorkoutSet()]
    }

    init(routineExercise: FitnessRoutineExercise) {
        catalogID = routineExercise.exerciseID
        name = routineExercise.name
        measurementSchema = routineExercise.measurementSchema
        isUnilateral = routineExercise.isUnilateral
        equipment = routineExercise.equipment
        groupID = routineExercise.groupID
        restSeconds = routineExercise.restSeconds ?? 90
        notes = routineExercise.notes ?? ""
        sets = []
        sets = (0..<max(1, routineExercise.targetSets ?? 1)).map { _ in
            LocalWorkoutSet(target: routineExercise, implements: implementCount)
        }
    }

    init(workoutExercise: FitnessWorkoutExercise) {
        catalogID = workoutExercise.exerciseID
        name = workoutExercise.name
        measurementSchema = workoutExercise.measurementSchema
        // Recorded sets keep how they were counted. Sets a routine only planned follow the catalogue.
        isUnilateral = workoutExercise.sets.contains { $0.sideCount == 2 }
            || (workoutExercise.isUnilateral && !workoutExercise.sets.contains { $0.status == "completed" })
        equipment = workoutExercise.equipment
        recordedImplementCount = workoutExercise.sets.lazy.compactMap(\.implementCount).first
        groupID = workoutExercise.groupID
        primaryMuscles = workoutExercise.primaryMuscles
        secondaryMuscles = workoutExercise.secondaryMuscles
        restSeconds = workoutExercise.restSeconds ?? 90
        notes = workoutExercise.notes ?? ""
        sets = []
        if recordedImplementCount == nil, recordsPerImplement, workoutExercise.isUnilateral {
            recordedImplementCount = 1
        }
        sets = workoutExercise.sets.map {
            LocalWorkoutSet(remote: $0, implements: recordsPerImplement ? implementCount : nil)
        }
    }

    var recordsPerImplement: Bool {
        guard let value = equipment?.lowercased() else { return recordedImplementCount != nil }
        return value.contains("dumbbell") || value.contains("kettlebell")
    }

    var implementCount: Int {
        guard recordsPerImplement else { return 1 }
        return recordedImplementCount ?? (recordsPerSide ? 1 : 2)
    }

    var recordsPerSide: Bool {
        isUnilateral == true
    }
}

struct LocalWorkoutSet: Codable, Identifiable, Equatable {
    var id = UUID()
    var setType = "working"
    var reps = ""
    var load = ""
    var durationSeconds = ""
    var distanceMeters = ""
    var rir = ""
    var isCompleted = false
    var completedAt: Date?
}

extension LocalWorkoutSet {
    init(target: FitnessRoutineExercise, implements: Int) {
        let load = target.targetLoadValue.map {
            FitnessNumber.kilograms($0, unit: target.targetLoadUnit) / Double(implements)
        }
        self.init(
            reps: target.targetRepsMin.map(String.init) ?? "",
            load: load.map { String($0) } ?? "",
            durationSeconds: target.targetDurationSeconds.map(String.init) ?? "",
            distanceMeters: target.targetDistanceMeters.map(FitnessNumber.string) ?? "",
            rir: target.targetRIR.map(FitnessNumber.string) ?? ""
        )
    }

    /// `implements` is how many weights make up the total, or nil when the total itself is entered.
    init(remote: FitnessWorkoutSet, implements: Int?) {
        var entered = remote.loadValue
        if let implements {
            entered = remote.loadPerImplement ?? entered.map { $0 / Double(implements) }
        }
        let storedLoad = entered.map { FitnessNumber.kilograms($0, unit: remote.loadUnit) }
        let load = remote.assistanceKG ?? remote.addedLoadKG ?? storedLoad
        self.init(
            setType: remote.setType,
            reps: remote.reps.map(String.init) ?? "",
            load: load.map { String($0) } ?? "",
            durationSeconds: remote.durationSeconds.map(String.init) ?? "",
            distanceMeters: remote.distanceMeters.map(FitnessNumber.string) ?? "",
            rir: remote.rir.map(FitnessNumber.string) ?? "",
            isCompleted: remote.status == "completed"
        )
    }
}

enum FitnessDate {
    static func string(_ date: Date) -> String {
        JournalCoding.wholeSeconds.string(from: date)
    }

    static func parse(_ value: String?) -> Date? {
        guard let value else { return nil }
        return JournalCoding.wholeSeconds.date(from: value) ?? JournalCoding.fractionalSeconds.date(from: value)
    }
}

enum FitnessNumber {
    static func string(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }

    static func counted(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }

    static func clock(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    static func kilograms(_ value: Double, unit: String?) -> Double {
        unit == "lb" || unit == "lbs" ? value * 0.45359237 : value
    }
}
