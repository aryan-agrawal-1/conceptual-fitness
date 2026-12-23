import XCTest
@testable import ConceptualFitness

private func exercise(
    _ id: String,
    restSeconds: Int = 90,
    schema: String = "reps_load",
    equipment: String = "barbell",
    isUnilateral: Bool = false
) throws -> FitnessExercise {
    let json = """
    {"id": "\(id)", "name": "Bench Press", "aliases": [], "instructions": [], "media": [], "equipment": "\(equipment)",
     "category": null, "movement_pattern": null, "primary_muscles": ["chest"], "secondary_muscles": ["triceps"],
     "measurement_schema": "\(schema)", "is_unilateral": \(isUnilateral), "default_rest_seconds": \(restSeconds),
     "is_curated": true, "is_custom": false, "is_favorite": false, "use_count": 0}
    """
    return try JSONDecoder().decode(FitnessExercise.self, from: Data(json.utf8))
}

@MainActor
final class FitnessTests: XCTestCase {
    private func withWorkout(_ body: (FitnessStore, [LocalWorkoutExercise]) throws -> Void) async throws {
        let store = FitnessStore(authStore: .signedOut, userID: "test-\(UUID().uuidString)")
        XCTAssertTrue(store.startWorkout())
        store.addExercise(try exercise("bench", restSeconds: 90))
        store.addExercise(try exercise("press", restSeconds: 60))
        let exercises = try XCTUnwrap(store.draft?.exercises)
        store.addSet(to: exercises[0].id)
        let result = Result { try body(store, store.draft?.exercises ?? []) }
        let discarded = await store.discardDraft()
        XCTAssertTrue(discarded)
        try result.get()
    }

    func testEditingAFieldChangesOnlyThatSet() async throws {
        try await withWorkout { store, exercises in
            let target = exercises[0].sets[1].id
            store[exercises[0].id, target, \.reps] = "8"
            store[exercises[0].id, target, \.load] = "62.5"

            let updated = try XCTUnwrap(store.draft?.exercises)
            XCTAssertEqual(updated[0].sets[1].reps, "8")
            XCTAssertEqual(updated[0].sets[1].load, "62.5")
            XCTAssertEqual(store[exercises[0].id, target, \.reps], "8")
            XCTAssertEqual(updated[0].sets[0], exercises[0].sets[0])
            XCTAssertEqual(updated[1], exercises[1])
        }
    }

    func testCompletingASetRecordsWhenAndUndoingClearsIt() async throws {
        try await withWorkout { store, exercises in
            let target = exercises[1].sets[0].id
            store[completed: exercises[1].id, target] = true
            XCTAssertTrue(store[completed: exercises[1].id, target])
            XCTAssertNotNil(store.draft?.exercises[1].sets[0].completedAt)

            store[completed: exercises[1].id, target] = false
            XCTAssertFalse(store[completed: exercises[1].id, target])
            XCTAssertNil(store.draft?.exercises[1].sets[0].completedAt)
        }
    }

    func testARemovedSetReadsAsEmptyAndIgnoresEdits() async throws {
        try await withWorkout { store, exercises in
            let removed = exercises[0].sets[0].id
            store.removeSet(removed, from: exercises[0].id)
            let before = store.draft

            store[exercises[0].id, removed, \.reps] = "5"

            XCTAssertEqual(store.draft, before)
            XCTAssertEqual(store[exercises[0].id, removed, \.reps], "")
            XCTAssertEqual(store[exercises[0].id, removed, \.setType], "working")
            XCTAssertFalse(store[completed: exercises[0].id, removed])
        }
    }
}

@MainActor
final class WorkoutSavingTests: XCTestCase {
    private let workouts = "/fitness/workouts"
    private let workout = "/fitness/workouts/server-1"
    private let userID = "test-\(UUID().uuidString)"

    override func setUp() async throws {
        AuthStubProtocol.reset()
        AuthStubProtocol.respond(to: "/auth/refresh", status: 200, body: """
        {"access_token": "access", "refresh_token": "refresh", "token_type": "bearer", "expires_in": 900}
        """)
        AuthStubProtocol.respond(to: "POST \(workouts)", status: 201, body: saved(revision: 1))
    }

    override func tearDown() async throws {
        AuthStubProtocol.respond(to: "DELETE \(workout)", status: 204, body: "")
        _ = await makeStore().discardDraft()
        ResponseCache.shared.removeAll()
    }

    func testEverySaveOfADraftNamesTheSameEditor() async throws {
        let store = try await startedStore()
        AuthStubProtocol.fail("PUT \(workout)")
        store.updateDraft { $0.notes = "First" }
        await store.syncNow()
        try? await store.finish(saveRoutineName: nil, weekdays: [])

        let relaunched = makeStore()
        AuthStubProtocol.respond(to: "PUT \(workout)", status: 200, body: saved(revision: 3, status: "completed"))
        try await relaunched.finish(saveRoutineName: nil, weekdays: [])

        let sent = AuthStubProtocol.bodies("POST", workouts) + AuthStubProtocol.bodies("PUT", workout)
        let editors = sent.map { $0["editor_id"] as? String }
        XCTAssertEqual(sent.count, 4)
        XCTAssertNotNil(editors[0])
        XCTAssertEqual(Set(editors).count, 1)
        XCTAssertNil(relaunched.draft)
    }

    func testTheEditorOnlySaysSavedOnceTheServerHasEverything() async throws {
        let store = try await startedStore()
        XCTAssertEqual(store.draftStatus, .saved)

        AuthStubProtocol.fail("PUT \(workout)")
        store.updateDraft { $0.notes = "Heavy" }
        XCTAssertEqual(store.draftStatus, .syncing)
        await store.syncNow()
        XCTAssertEqual(store.draftStatus, .waiting)
        XCTAssertEqual(makeStore().draftStatus, .waiting)

        AuthStubProtocol.respond(to: "PUT \(workout)", status: 200, body: saved(revision: 2))
        await store.syncNow()
        XCTAssertEqual(store.draftStatus, .saved)
        XCTAssertEqual(makeStore().draftStatus, .saved)
    }

    func testAnEditDuringASaveIsNotReportedAsSaved() async throws {
        let store = try await startedStore()
        AuthStubProtocol.respond(to: "PUT \(workout)", status: 200, body: saved(revision: 2), delay: 0.2)
        store.updateDraft { $0.notes = "First" }

        async let sync: Void = store.syncNow()
        for _ in 0..<400 where AuthStubProtocol.count(workout) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        store.updateDraft { $0.notes = "Second" }
        await sync

        XCTAssertEqual(store.draftStatus, .syncing)
    }

    func testASaveSendsEveryRecordedValueUnderTheServersNames() async throws {
        let store = makeStore()
        XCTAssertTrue(store.startWorkout())
        store.addExercise(try exercise("barbell"))
        store.addExercise(try exercise("dumbbells", schema: "duration_load", equipment: "Dumbbell"))
        store.addExercise(try exercise("one-arm", equipment: "Dumbbell", isUnilateral: true))
        store.addExercise(try exercise("assisted", schema: "assisted_reps", equipment: "machine"))
        store.addExercise(try exercise("weighted", schema: "bodyweight_reps", equipment: "body only"))
        for exercise in try XCTUnwrap(store.draft?.exercises) {
            store[exercise.id, exercise.sets[0].id, \.reps] = "8"
            store[exercise.id, exercise.sets[0].id, \.load] = "20"
            store[exercise.id, exercise.sets[0].id, \.rir] = "2"
            store[exercise.id, exercise.sets[0].id, \.durationSeconds] = "45"
            store[exercise.id, exercise.sets[0].id, \.distanceMeters] = "30"
        }
        store.updateDraft { draft in
            draft.title = "Push"
            draft.sessionRPE = "7"
            draft.exercises[0].groupID = "pair"
            draft.exercises[0].notes = "Slow"
            draft.exercises[0].sets[0].isCompleted = true
            draft.exercises[0].sets[0].completedAt = draft.startTime
        }
        let draft = try XCTUnwrap(store.draft)

        await store.syncNow()
        AuthStubProtocol.respond(to: "PUT \(workout)", status: 200, body: saved(revision: 2))
        store.updateDraft { $0.notes = "Heavy" }
        await store.syncNow()

        let created = try XCTUnwrap(AuthStubProtocol.bodies("POST", workouts).first)
        let updated = try XCTUnwrap(AuthStubProtocol.bodies("PUT", workout).first)
        let shared: [String: Any] = [
            "editor_id": try XCTUnwrap(draft.editorID),
            "workout_type": "strength",
            "title": "Push",
            "start_time": FitnessDate.string(draft.startTime),
            "timezone": TimeZone.current.identifier,
            "status": "active",
            "session_rpe": 7,
            "exercises": try XCTUnwrap(created["exercises"]),
        ]
        XCTAssertEqual(
            created as NSDictionary,
            shared.merging(["client_id": draft.clientID]) { $1 } as NSDictionary
        )
        XCTAssertEqual(
            updated as NSDictionary,
            shared.merging(["revision": 1, "notes": "Heavy"]) { $1 } as NSDictionary
        )

        let exercises = try XCTUnwrap(created["exercises"] as? [[String: Any]])
        let recorded: [String: Any] = [
            "set_type": "working", "status": "planned", "reps": 8, "rir": 2, "load_unit": "kg",
            "duration_seconds": 45, "distance_meters": 30,
        ]
        let loads: [[String: Any]] = [
            ["load_value": 20, "status": "completed", "completed_at": FitnessDate.string(draft.startTime)],
            ["load_value": 40, "load_per_implement": 20, "implement_count": 2],
            ["load_value": 20, "load_per_implement": 20, "implement_count": 1, "side_count": 2],
            ["assistance_kg": 20],
            ["added_load_kg": 20],
        ]
        XCTAssertEqual(
            exercises.map { ($0["sets"] as? [[String: Any]])?.first as NSDictionary? },
            loads.map { recorded.merging($0) { $1 } as NSDictionary }
        )
        var first = exercises[0]
        first["sets"] = nil
        XCTAssertEqual(first as NSDictionary, [
            "exercise_id": "barbell", "name": "Bench Press", "measurement_schema": "reps_load",
            "group_id": "pair", "primary_muscles": ["chest"], "secondary_muscles": ["triceps"],
            "rest_seconds": 90, "notes": "Slow",
        ] as NSDictionary)
    }

    func testACustomExerciseIsSentUnderTheServersNames() async throws {
        AuthStubProtocol.respond(to: "POST /fitness/exercises", status: 500, body: "{}")
        let client = FitnessAPIClient(authStore: makeAuthStore(), userID: userID)

        _ = try? await client.saveCustomExercise(
            replacing: nil,
            name: "Sled Push",
            schema: "duration_distance",
            equipment: "sled",
            primaryMuscles: ["quads"],
            isUnilateral: true
        )

        let sent = try XCTUnwrap(AuthStubProtocol.bodies("POST", "/fitness/exercises").first)
        XCTAssertEqual(sent as NSDictionary, [
            "name": "Sled Push",
            "aliases": [],
            "instructions": [],
            "equipment": "sled",
            "category": "strength",
            "primary_muscles": ["quads"],
            "secondary_muscles": [],
            "measurement_schema": "duration_distance",
            "is_unilateral": true,
            "default_rest_seconds": 90
        ] as NSDictionary)
    }

    func testAnAutomaticRetryKeepsTheRoutineChoices() async throws {
        let store = try await startedStore()
        store.addExercise(try exercise("barbell"))
        store.updateDraft { draft in
            draft.routineID = "routine-1"
            draft.exercises[0].sets[0].reps = "8"
            draft.exercises[0].sets[0].load = "60"
            draft.exercises[0].sets[0].rir = "2"
            draft.exercises[0].sets[0].durationSeconds = "45"
            draft.exercises[0].sets[0].distanceMeters = "30"
        }
        AuthStubProtocol.fail("PUT \(workout)")
        try? await store.finish(saveRoutineName: "Push day", weekdays: [1, 4], updateSourceRoutine: true)
        XCTAssertEqual(AuthStubProtocol.count("\(workout)/save-as-routine"), 0)

        AuthStubProtocol.respond(to: "PUT \(workout)", status: 200, body: saved(revision: 2, status: "completed"))
        AuthStubProtocol.respond(to: "/fitness/overview", status: 200, body: """
        {"active_workout": null, "due_routines": [], "recent_workouts": [], "routines": [
         {"id": "routine-1", "name": "Legs", "notes": null, "scheduled_weekdays": [], "is_favorite": false,
          "last_performed_at": null, "exercises": []}]}
        """)
        let relaunched = makeStore()
        await relaunched.load()

        let routine = try XCTUnwrap(AuthStubProtocol.bodies("POST", "\(workout)/save-as-routine").first)
        XCTAssertEqual(routine["name"] as? String, "Push day")
        XCTAssertEqual(routine["scheduled_weekdays"] as? [Int], [1, 4])
        let updated = AuthStubProtocol.bodies("PUT", "/fitness/routines/routine-1")
        XCTAssertEqual(updated.count, 1)
        XCTAssertEqual(updated.first as NSDictionary?, [
            "name": "Legs", "scheduled_weekdays": [Int](), "is_favorite": false, "exercises": [[
                "exercise_id": "barbell", "name": "Bench Press", "measurement_schema": "reps_load",
                "target_sets": 1, "target_reps_min": 8, "target_reps_max": 8, "target_load_value": 60,
                "target_load_unit": "kg", "target_rir": 2, "target_duration_seconds": 45,
                "target_distance_meters": 30, "rest_seconds": 90,
            ]],
        ] as NSDictionary)
        XCTAssertNil(relaunched.draft)
    }

    func testAWorkoutDeletedElsewhereCanBeDiscarded() async throws {
        let store = try await startedStore()
        AuthStubProtocol.respond(to: "DELETE \(workout)", status: 404, body: #"{"detail": "Workout not found"}"#)

        let discarded = await store.discardDraft()

        XCTAssertTrue(discarded)
        XCTAssertNil(store.draft)
        XCTAssertNil(makeStore().draft)
    }

    func testAWorkoutIsKeptWhenTheServerCannotDeleteIt() async throws {
        let store = try await startedStore()
        for status in [nil, 500] {
            if let status {
                AuthStubProtocol.respond(to: "DELETE \(workout)", status: status, body: "{}")
            } else {
                AuthStubProtocol.fail("DELETE \(workout)")
            }
            let discarded = await store.discardDraft()
            XCTAssertFalse(discarded)
            XCTAssertNotNil(store.draft)
        }
    }

    private func startedStore() async throws -> FitnessStore {
        let store = makeStore()
        XCTAssertTrue(store.startWorkout())
        await store.syncNow()
        XCTAssertEqual(store.draft?.serverID, "server-1")
        return store
    }

    private func makeStore() -> FitnessStore {
        FitnessStore(authStore: makeAuthStore(), userID: userID)
    }

    private func makeAuthStore() -> AuthStore {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AuthStubProtocol.self]
        let keychain = MemoryKeychain()
        keychain.refreshToken = "refresh"
        return AuthStore(
            baseURL: URL(string: "http://auth.test")!,
            session: URLSession(configuration: configuration),
            keychain: keychain
        )
    }

    private func saved(revision: Int, status: String = "active") -> String {
        """
        {"id": "server-1", "client_id": null, "routine_id": null, "title": "Strength Workout", "workout_type": "strength",
         "status": "\(status)", "origin": "manual", "start_time": "2026-12-23T10:00:00Z", "end_time": null,
         "date": "2026-12-23", "duration_seconds": 0, "timezone": "UTC", "notes": null, "session_rpe": null,
         "revision": \(revision), "awaiting_wearable": true, "completed_at": null,
         "summary": {"exercise_count": 0, "completed_set_count": 0, "volume_kg": 0},
         "muscles_trained": [], "sources": [], "exercises": []}
        """
    }
}
