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
