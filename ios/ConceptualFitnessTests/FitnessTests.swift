import XCTest
@testable import ConceptualFitness

@MainActor
final class FitnessTests: XCTestCase {
    private func exercise(_ id: String, restSeconds: Int) throws -> FitnessExercise {
        let json = """
        {"id": "\(id)", "name": "Bench Press", "aliases": [], "instructions": [], "media": [], "equipment": "barbell",
         "category": null, "movement_pattern": null, "primary_muscles": ["chest"], "secondary_muscles": [],
         "measurement_schema": "reps_load", "is_unilateral": false, "default_rest_seconds": \(restSeconds),
         "is_curated": true, "is_custom": false, "is_favorite": false, "use_count": 0}
        """
        return try JSONDecoder().decode(FitnessExercise.self, from: Data(json.utf8))
    }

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

    func testAnAutomaticRetryKeepsTheRoutineChoices() async throws {
        let store = try await startedStore()
        store.updateDraft { $0.routineID = "routine-1" }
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
        XCTAssertEqual(AuthStubProtocol.bodies("PUT", "/fitness/routines/routine-1").count, 1)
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
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AuthStubProtocol.self]
        let keychain = MemoryKeychain()
        keychain.refreshToken = "refresh"
        let authStore = AuthStore(
            baseURL: URL(string: "http://auth.test")!,
            session: URLSession(configuration: configuration),
            keychain: keychain
        )
        return FitnessStore(authStore: authStore, userID: userID)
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
