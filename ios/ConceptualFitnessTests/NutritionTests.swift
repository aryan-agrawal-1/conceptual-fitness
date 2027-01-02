import SwiftUI
import XCTest
@testable import ConceptualFitness

private let day = "2026-12-20"

private func food(_ name: String? = "Soup", on date: String = day, at time: String = "12:30", meal: Meal? = .lunch,
                  kcal: Double? = nil, protein: Double? = nil, origin: String = "manual", source: String? = nil) -> FoodValue {
    FoodValue(entryDate: date, loggedAt: "\(date)T\(time):00.000Z", origin: source == nil ? origin : "imported", name: name, meal: meal,
              caloriesKcal: kcal, proteinG: protein, sourceName: source)
}

private func log(_ id: String, _ value: FoodValue?, copyOf: String? = nil, edited: String = "2026-12-20T13:00:00.000Z",
                 mutation: String = "m", correction: FoodCorrection? = nil) -> NutritionLog<FoodValue> {
    NutritionLog(id: id, editedAt: edited, mutationId: mutation, deleted: value == nil, copyOf: copyOf, value: value,
                 correction: correction.map { LogCorrection(editedAt: edited, mutationId: mutation, value: $0) })
}

final class NutritionDayTests: XCTestCase {
    private func summary(_ logs: NutritionLog<FoodValue>..., water: Double? = nil) -> NutritionDay {
        var snapshot = NutritionSnapshot()
        snapshot.merge(logs.map(NutritionChange.food))
        if let water {
            snapshot.edit(\.water, id: "w", value: WaterValue(entryDate: day, loggedAt: "\(day)T09:00:00Z", amountMl: water))
        }
        return NutritionDay.byDate(snapshot)[day] ?? NutritionDay()
    }

    func testCopiesFromAnotherSourceAreLeftOut() {
        let result = summary(log("a", food(kcal: 620)), log("g", food(kcal: 620), copyOf: "a"), log("m", food(kcal: 80)))
        XCTAssertEqual(result.total(.calories), 700)
        XCTAssertEqual(result.food.count, 2)
    }

    func testUnknownAmountsStayUnknown() {
        let result = summary(log("a", food(kcal: 100, protein: 5)), log("b", food(kcal: 50)))
        XCTAssertEqual(result.total(.protein), 5)
        XCTAssertNil(result.total(.fat))
        XCTAssertTrue(result.hasPartialTotals)
        XCTAssertFalse(summary(log("a", food(kcal: 0))).hasPartialTotals)
        XCTAssertNil(Nutrient.protein.text(nil))
        XCTAssertNil(summary(log("a", food(kcal: 100))).waterMl)
    }

    func testFoodAndWaterAreListedTogetherNewestFirst() {
        let result = summary(log("late", food("Pie", at: "13:00")), log("early", food("Toast", at: "08:00")), water: 250)
        XCTAssertEqual(result.entries.map(\.id), ["late", "w", "early"])
    }

    func testPourLayersFollowTheMacros() {
        let result = summary(log("a", food(kcal: 500, protein: 30)))
        let pour = NutritionPour(day: result, fullCalories: 1000, hidesNumbers: false)
        XCTAssertEqual(pour.shares, [1, nil, nil])
        XCTAssertEqual(pour.heights(label: 40, spare: 80), [80, 0, 0])
        let hidden = NutritionPour(day: result, fullCalories: 1000, hidesNumbers: true)
        XCTAssertEqual(hidden.heights(label: 40, spare: 80), [120, 0, 0])
        XCTAssertEqual(NutritionPour(day: NutritionDay(), fullCalories: nil, hidesNumbers: false)
            .heights(label: 40, spare: 80), [20, 0, 0])
        let quickEntry = NutritionPour(day: summary(log("q", food(kcal: 500))), fullCalories: 1000, hidesNumbers: false)
        XCTAssertTrue(quickEntry.isUnlisted)
        XCTAssertEqual(quickEntry.heights(label: 40, spare: 80), [80, 0, 0])
    }

    func testGoalsLastUntilTheNextOnesStart() {
        var snapshot = NutritionSnapshot()
        snapshot.setGoals(GoalValue(proteinG: 120), from: "2026-12-01")
        snapshot.setGoals(GoalValue(proteinG: 150), from: "2026-12-10")
        snapshot.setGoals(GoalValue(), from: "2026-12-20")
        XCTAssertTrue(snapshot.goals(on: "2026-11-30").isEmpty)
        XCTAssertEqual(snapshot.goals(on: "2026-12-09").proteinG, 120)
        XCTAssertEqual(snapshot.goals(on: "2026-12-19").proteinG, 150)
        XCTAssertTrue(snapshot.goals(on: "2026-12-25").isEmpty)
    }

    func testLayersFillTowardsTheirGoals() {
        let result = summary(log("a", food(kcal: 500, protein: 35)))
        let goals = GoalValue(proteinG: 140, carbsG: 200)
        let pour = NutritionPour(day: result, goals: goals, fullCalories: nil, hidesNumbers: false)
        XCTAssertEqual(pour.reaches, [0.25, 0, nil])
        XCTAssertEqual(pour.heights(label: 28, spare: 24), [40, 40, 0])
        XCTAssertEqual(NutritionPour(day: result, goals: GoalValue(proteinG: 20), fullCalories: nil, hidesNumbers: false).reaches,
                       [1, nil, nil])
        XCTAssertNil(NutritionPour(day: result, goals: goals, fullCalories: nil, hidesNumbers: true).reaches)
    }

    func testCalorieGoalIsARangeAgainstWhatWasBurned() throws {
        let range = try XCTUnwrap(CalorieRange(-200 ... -100, burned: 2150))
        XCTAssertEqual([range.low, range.high], [1950, 2050])
        XCTAssertEqual(range.text, "1950–2050 kcal")
        XCTAssertEqual(range.status(eaten: 2000), "In your range")
        XCTAssertEqual(range.status(eaten: 2050), "In your range")
        XCTAssertEqual(range.status(eaten: 1510), "440 below your range")
        XCTAssertEqual(range.status(eaten: 2170), "120 above your range")
        XCTAssertEqual(CalorieRange(100...300, burned: 2150)?.low, 2250)
        XCTAssertNil(CalorieRange(-200 ... -100, burned: nil))
        XCTAssertNil(CalorieRange(nil, burned: 2150))
    }

    func testGoalDraftKeepsItsRangeInOrderAndWarnsAboutEatingVeryLittle() {
        var draft = GoalDraft(GoalValue(balanceFromKcal: -200, balanceToKcal: -100))
        draft.balanceFrom = 50
        XCTAssertEqual(draft.balance, 50...100)
        draft.balanceTo = -700
        XCTAssertEqual(draft.balance, -750 ... -700)
        XCTAssertNil(draft.warning(sex: "female", burned: 2000))
        XCTAssertNotNil(draft.warning(sex: "male", burned: 2000))
        XCTAssertNil(draft.warning(sex: "male", burned: nil))
        draft.balanceTo = -1500
        XCTAssertEqual(draft.balance, -1500 ... -1450)
        draft.balanceFrom = 1500
        XCTAssertEqual(draft.balance, 1450...1500)
        for bad in ["0", "-5", "lots", "100001"] {
            draft.amounts[.protein] = bad
            XCTAssertNotNil(draft.problem, bad)
        }
        draft.amounts[.protein] = ""
        XCTAssertNil(draft.problem)
        XCTAssertNil(draft.value.proteinG)
    }

    func testDashboardCardHidesNumbers() {
        let result = summary(log("a", food(kcal: 620, protein: 40)), water: 250)
        func text(_ day: NutritionDay, hidden: Bool) -> String {
            NutritionDashboardCard.summary(day, units: .metric, hidesNumbers: hidden)
        }
        XCTAssertEqual(text(result, hidden: false), "620 kcal · 40 g protein · 250 ml water")
        XCTAssertEqual(text(result, hidden: true), "Logged today")
        XCTAssertEqual(text(NutritionDay(), hidden: true), "Nothing logged today")
    }

    func testFoodBelongsToTheDayInTheAccountsTimeZone() {
        var draft = FoodDraft(meal: .snack, loggedAt: JournalCoding.instant("2026-12-20T23:30:00Z"))
        draft.name = "Toast"
        XCTAssertEqual(draft.value(timezone: "Europe/Berlin").entryDate, "2026-12-21")
        let moved = NutritionTime.sameTime(as: JournalCoding.instant("2026-12-20T07:15:00Z"), on: "2026-07-01", timezone: "Europe/London")
        XCTAssertEqual(JournalCoding.timestamp(moved), "2026-07-01T06:15:00.000Z")
    }

    func testDraftNeedsAUsableEntry() {
        var draft = FoodDraft(meal: .lunch, loggedAt: Date())
        XCTAssertNotNil(draft.problem)
        draft.amounts[.calories] = "250"
        XCTAssertNil(draft.problem)
        XCTAssertNil(draft.value(timezone: "UTC").proteinG)
        for bad in ["-1", "lots", "100001"] {
            draft.amounts[.calories] = bad
            XCTAssertNotNil(draft.problem, bad)
        }
    }
}

final class ImportedFoodTests: XCTestCase {
    private func duplicates(_ logs: NutritionLog<FoodValue>...) -> [String: String] { FoodDuplicates.find(in: logs) }

    func testTheSameFoodInTwoAppsIsFlaggedOnBoth() {
        let mine = log("m", food("Bean chilli", at: "12:30", kcal: 600))
        let theirs = food("Chilli, beans & rice", at: "13:10", meal: nil, kcal: 630, source: "Fitbit")
        XCTAssertEqual(duplicates(mine, log("f", theirs)), ["m": "f", "f": "m"])
        XCTAssertEqual(duplicates(log("a", food(at: "12:30", kcal: 600, source: "Lifesum")), log("f", food(at: "12:40", source: "Fitbit"))),
                       ["a": "f", "f": "a"])
        XCTAssertEqual(duplicates(mine, log("f", food(nil, at: "19:00", kcal: 600, source: "Fitbit"))), ["m": "f", "f": "m"])
    }

    func testFoodsThatOnlyLookAlikeAreNotFlagged() {
        let mine = log("m", food("Soup", at: "12:30", kcal: 300))
        XCTAssertEqual(duplicates(mine, log("n", food("Soup", at: "12:30", kcal: 300))), [:])
        XCTAssertEqual(duplicates(log("a", food(kcal: 300, source: "Fitbit")), log("b", food(kcal: 300, source: "Fitbit"))), [:])
        XCTAssertEqual(duplicates(mine, log("f", food("Soup", kcal: 450, source: "Fitbit"))), [:])
        XCTAssertEqual(duplicates(mine, log("f", food("Toast", kcal: 300, source: "Fitbit"))), [:])
        XCTAssertEqual(duplicates(mine, log("f", food("Soup", at: "19:00", meal: .dinner, kcal: 300, source: "Fitbit"))), [:])
        XCTAssertEqual(duplicates(mine, log("f", food(nil, source: "Fitbit"))), [:])
        XCTAssertEqual(duplicates(mine, log("f", food(kcal: 300, source: "Fitbit"), correction: FoodCorrection(counts: true))), [:])
    }

    func testSnacksHoursApartAreNotFlagged() {
        func apple(at time: String, source: String? = nil) -> FoodValue {
            food("Apple", at: time, meal: .snack, kcal: 80, source: source)
        }
        XCTAssertEqual(duplicates(log("m", apple(at: "23:58")), log("f", apple(at: "16:00", source: "Fitbit"))), [:])
        XCTAssertEqual(duplicates(log("m", apple(at: "16:30")), log("f", apple(at: "16:00", source: "Fitbit"))), ["m": "f", "f": "m"])
    }

    func testTheClosestDuplicateIsShown() {
        let result = duplicates(
            log("far", food(at: "12:00", kcal: 300)), log("near", food(at: "12:55", kcal: 300)),
            log("f", food(at: "13:00", kcal: 300, source: "Fitbit"))
        )
        XCTAssertEqual(result["f"], "near")
    }

    func testAFoodLeftOutStaysListedButDoesNotCount() {
        var snapshot = NutritionSnapshot()
        snapshot.merge([.food(log("m", food(kcal: 300))),
                        .food(log("f", food(kcal: 300, source: "Fitbit"), correction: FoodCorrection(counts: false)))])
        let result = NutritionDay.byDate(snapshot)[day]
        XCTAssertEqual(result?.total(.calories), 300)
        XCTAssertEqual(result?.entries.map(\.id).sorted(), ["f", "m"])
        XCTAssertEqual(result?.duplicates, [:])
    }

    func testACorrectionKeepsOnlyWhatWasChanged() {
        var imported = food("Salmon", kcal: 500, protein: 30.123456, source: "Fitbit")
        var correction = FoodCorrection(counts: true)
        var draft = FoodDraft(imported)
        draft.amounts[.calories] = "650"
        draft.meal = .dinner
        draft.correct(&correction, of: imported, timezone: "UTC")
        XCTAssertEqual(correction, FoodCorrection(counts: true, meal: .dinner, caloriesKcal: 650))

        imported.proteinG = 35
        XCTAssertEqual(imported.applying(correction).proteinG, 35)
        XCTAssertEqual(imported.applying(correction).caloriesKcal, 650)

        draft = FoodDraft(imported.applying(correction))
        draft.amounts[.calories] = ""
        draft.meal = .lunch
        draft.correct(&correction, of: imported, timezone: "UTC")
        XCTAssertFalse(correction.changesValues)
    }

    func testACorrectedTimeMovesTheFoodToItsDay() {
        let imported = food(source: "Fitbit")
        var correction = FoodCorrection(), draft = FoodDraft(imported)
        draft.loggedAt = JournalCoding.instant("2026-12-19T23:30:00Z")
        draft.correct(&correction, of: imported, timezone: "UTC")
        XCTAssertEqual(imported.applying(correction).entryDate, "2026-12-19")
        draft.loggedAt = JournalCoding.instant(imported.loggedAt)
        draft.correct(&correction, of: imported, timezone: "UTC")
        XCTAssertEqual(correction, FoodCorrection())
    }
}

@MainActor
private final class FakeNutritionServer {
    var rows: [String: [String: Any]] = [:]
    var revision = 0
    var burned: [String: Double] = [:]
    var isOffline = false
    var rejectsFutureChanges = false
    var uploads: [[String: Any]] = []
    var duringUpload: (() -> Void)?
    var duringBurned: (() -> Void)?

    func save(_ row: [String: Any]) {
        revision += 1
        rows[Self.key(row)] = row.merging(["revision": revision]) { $1 }
    }

    static func key(_ row: [String: Any]) -> String { (row["id"] ?? row["start_date"]) as! String }

    func handle(_ request: URLRequest) async throws -> Data {
        if isOffline { throw URLError(.notConnectedToInternet) }
        if request.url!.path == "/nutrition/burned" {
            duringBurned?()
            duringBurned = nil
            return try JSONSerialization.data(withJSONObject: ["days": burned.map { ["date": $0, "burned_kcal": $1, "is_estimate": false] }])
        }
        if request.httpMethod != "POST" {
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: true)?.queryItems ?? []
            let after = Int(query.first { $0.name == "after" }?.value ?? "") ?? 0
            let changes = rows.values.filter { $0["revision"] as! Int > after }
            return try JSONSerialization.data(withJSONObject: ["changes": changes, "cursor": revision, "has_more": false])
        }
        let change = duringUpload
        duringUpload = nil
        change?()
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: [[String: Any]]]
        var acknowledged: [[String: Any]] = []
        var heldBack = false
        for (kind, list) in [("food", "food"), ("water", "water"), ("goal", "goals")] {
            for item in body[list] ?? [] {
                uploads.append(item)
                if rejectsFutureChanges, JournalCoding.instant(item["edited_at"] as! String) > Date().addingTimeInterval(300) {
                    heldBack = true
                    continue
                }
                save(item.merging(["kind": kind]) { $1 })
                acknowledged.append(rows[Self.key(item)]!)
            }
        }
        for kind in ["food", "water"] {
            for item in body["\(kind)_corrections"] ?? [] {
                uploads.append(item)
                guard var row = rows[Self.key(item)] else { throw HTTPResponseError(statusCode: 422, code: "not_imported") }
                row["correction"] = item.filter { $0.key != "id" }
                save(row)
                acknowledged.append(rows[Self.key(item)]!)
            }
        }
        if heldBack { throw HTTPResponseError(statusCode: 422, code: "clock_ahead") }
        return try JSONSerialization.data(withJSONObject: ["acknowledgements": acknowledged])
    }
}

@MainActor
final class NutritionStoreTests: XCTestCase {
    private var directory: URL!
    private var server: FakeNutritionServer!
    private var stores: [NutritionStore] = []
    private var fileURL: URL { directory.appending(path: "nutrition.json") }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        server = FakeNutritionServer()
    }

    override func tearDown() async throws {
        stores.forEach { $0.stop() }
        stores = []
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeStore() -> NutritionStore {
        let server = server!
        let store = NutritionStore(authStore: .signedOut, userID: "test", fileURL: fileURL, perform: { try await server.handle($0) })
        store.timezone = "UTC"
        stores.append(store)
        return store
    }

    private func calories(_ store: NutritionStore) -> Double? { store.day(day).total(.calories) }

    func testGoalsReachOtherDevicesAndPastDaysKeepTheirs() async {
        let store = makeStore()
        XCTAssertTrue(store.saveGoals(GoalValue(balanceFromKcal: -200, balanceToKcal: -100, proteinG: 140)))
        await store.synchronize()
        XCTAssertFalse(store.needsRetry)
        XCTAssertNil(store.calorieRange(on: store.today))
        server.burned[store.today] = 2150
        await store.synchronize()
        XCTAssertEqual(store.calorieRange(on: store.today)?.high, 2050)
        store.stop()
        try? FileManager.default.removeItem(at: fileURL)

        let other = makeStore()
        await other.synchronize()
        XCTAssertEqual(other.goals(on: other.today), GoalValue(balanceFromKcal: -200, balanceToKcal: -100, proteinG: 140))
        XCTAssertTrue(other.goals(on: JournalDay.previous(other.today)).isEmpty)
    }

    func testFilesSavedBeforeGoalsStillOpen() throws {
        let old = #"{"food":{},"water":{},"unsent":[],"cursor":7,"hasSynced":true}"#
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(old.utf8).write(to: fileURL)
        let store = makeStore()
        XCTAssertFalse(store.storageBlocked)
        XCTAssertEqual(store.snapshot.cursor, 7)
    }

    func testFoodLoggedOfflineSurvivesARestartAndSyncsLater() async {
        server.isOffline = true
        let store = makeStore()
        XCTAssertTrue(store.saveFood(food(kcal: 300)))
        await store.synchronize()
        XCTAssertNotNil(store.message)
        XCTAssertTrue(store.needsRetry)
        store.stop()

        server.isOffline = false
        let restarted = makeStore()
        XCTAssertEqual(calories(restarted), 300)
        await restarted.synchronize()

        XCTAssertNil(restarted.message)
        XCTAssertFalse(restarted.needsRetry)
        XCTAssertEqual(server.rows.count, 1)
    }

    func testUploadsHoldOnlyWhatTheServerAccepts() async throws {
        let store = makeStore()
        store.saveFood(food(kcal: 300))
        store.addWater(250, on: day)
        await store.synchronize()

        XCTAssertEqual(server.uploads.count, 2)
        for upload in server.uploads {
            XCTAssertEqual(Set(upload.keys), ["id", "edited_at", "mutation_id", "deleted", "value"])
        }
        let values = server.uploads.compactMap { $0["value"] as? [String: Any] }
        XCTAssertEqual(Set(values[0].keys), ["entry_date", "logged_at", "origin", "name", "meal", "calories_kcal"])
        XCTAssertEqual(Set(values[1].keys), ["entry_date", "logged_at", "origin", "amount_ml"])
    }

    func testDeletingSendsNoValueAndRemovesTheFood() async throws {
        let store = makeStore()
        store.saveFood(food(kcal: 300), id: "a")
        await store.synchronize()
        store.deleteFood("a")
        XCTAssertNil(calories(store))
        await store.synchronize()

        let upload = try XCTUnwrap(server.uploads.last)
        XCTAssertEqual(upload["deleted"] as? Bool, true)
        XCTAssertNil(upload["value"])
        XCTAssertNil(store.snapshot.food["a"])
        XCTAssertFalse(store.needsRetry)
    }

    func testAnEditMadeDuringAnUploadIsKeptAndSent() async {
        let store = makeStore()
        store.saveFood(food(kcal: 300), id: "a")
        server.duringUpload = { store.saveFood(food(kcal: 450), id: "a") }

        await store.synchronize()

        XCTAssertEqual(calories(store), 450)
        XCTAssertEqual((server.rows["a"]?["value"] as? [String: Any])?["calories_kcal"] as? Double, 450)
        XCTAssertFalse(store.needsRetry)
    }

    func testAnEditMadeWhileLoadingCaloriesBurnedIsSent() async {
        let store = makeStore()
        server.duringBurned = { store.saveFood(food(kcal: 450), id: "a") }

        await store.synchronize()
        for _ in 0..<100 where store.needsRetry { try? await Task.sleep(for: .milliseconds(10)) }

        XCTAssertNotNil(server.rows["a"])
        XCTAssertFalse(store.needsRetry)
    }

    func testAFoodThatBecomesACopyStopsCounting() async {
        let store = makeStore()
        func row(_ id: String, copyOf: Any) -> [String: Any] {
            ["kind": "food", "id": id, "edited_at": "2026-12-20T13:00:00Z", "mutation_id": "m", "deleted": false, "copy_of": copyOf,
             "value": ["entry_date": day, "logged_at": "2026-12-20T12:00:00Z", "origin": "imported", "name": "Chilli",
                       "calories_kcal": 620, "protein_g": NSNull(), "source_name": "Fitbit"] as [String: Any]]
        }
        server.save(row("google", copyOf: NSNull()))
        await store.synchronize()
        XCTAssertEqual(calories(store), 620)

        server.save(row("apple", copyOf: NSNull()))
        server.save(row("google", copyOf: "apple"))
        await store.synchronize()

        XCTAssertEqual(calories(store), 620)
        XCTAssertEqual(store.day(day).food.map(\.id), ["apple"])
    }

    private func importFood(_ id: String = "f", kcal: Double) {
        var row = server.rows[id] ?? ["kind": "food", "id": id, "deleted": false]
        row["edited_at"] = "2026-12-20T13:00:00Z"
        row["mutation_id"] = UUID().uuidString
        row["value"] = ["entry_date": day, "logged_at": "2026-12-20T12:00:00Z", "origin": "imported", "name": "Chilli",
                        "calories_kcal": kcal, "protein_g": 20, "source_name": "Fitbit"] as [String: Any]
        server.save(row)
    }

    func testACorrectionMadeOfflineSurvivesALaterImportAndSyncs() async throws {
        let store = makeStore()
        importFood(kcal: 600)
        await store.synchronize()
        server.isOffline = true
        XCTAssertTrue(store.correctFood("f") { $0.caloriesKcal = 700 })
        XCTAssertEqual(calories(store), 700)
        XCTAssertTrue(store.needsRetry)
        store.stop()

        server.isOffline = false
        importFood(kcal: 620)
        let restarted = makeStore()
        await restarted.synchronize()

        XCTAssertEqual(calories(restarted), 700)
        XCTAssertEqual(restarted.snapshot.food["f"]?.value?.caloriesKcal, 620)
        XCTAssertFalse(restarted.needsRetry)
        let upload = try XCTUnwrap(server.uploads.last)
        XCTAssertEqual(Set(upload.keys), ["id", "edited_at", "mutation_id", "value"])
        XCTAssertEqual(upload["value"] as? [String: Double], ["calories_kcal": 700])

        XCTAssertTrue(restarted.correctFood("f") { $0 = FoodCorrection() })
        await restarted.synchronize()
        XCTAssertEqual(calories(restarted), 620)
        XCTAssertNil(server.uploads.last?["value"])
    }

    func testACorrectionIsDroppedWhenTheImportIsDeleted() async {
        let store = makeStore()
        importFood(kcal: 600)
        await store.synchronize()
        server.isOffline = true
        store.correctFood("f") { $0.counts = false }
        server.isOffline = false
        server.save(["kind": "food", "id": "f", "deleted": true, "edited_at": "2026-12-20T14:00:00Z", "mutation_id": "d"])
        await store.synchronize()
        XCTAssertTrue(store.day(day).entries.isEmpty)
        XCTAssertFalse(store.needsRetry)
        XCTAssertTrue(server.uploads.isEmpty)
    }

    func testADuplicateCanBeLeftOutOrKept() async throws {
        let store = makeStore()
        importFood(kcal: 600)
        await store.synchronize()
        store.saveFood(food("Chilli", at: "12:10", kcal: 600), id: "m")
        let mine = try XCTUnwrap(store.snapshot.food["m"])
        let theirs = try XCTUnwrap(store.duplicate(of: mine))
        XCTAssertEqual(theirs.id, "f")
        XCTAssertEqual(calories(store), 1200)

        XCTAssertTrue(store.keepBoth(mine, theirs))
        XCTAssertNil(store.duplicate(of: mine))
        XCTAssertEqual(calories(store), 1200)
        XCTAssertTrue(store.correctFood("f") { $0.counts = false })
        XCTAssertEqual(calories(store), 600)
        await store.synchronize()
        XCTAssertFalse(store.needsRetry)
        XCTAssertEqual(calories(store), 600)
    }

    func testChangesFromAFastClockAreRedatedAndSent() async throws {
        let store = makeStore()
        store.saveFood(food(kcal: 300), id: "a")
        store.stop()
        var saved = try JSONDecoder().decode(NutritionSnapshot.self, from: Data(contentsOf: fileURL))
        saved.food["a"]?.editedAt = JournalCoding.timestamp(Date().addingTimeInterval(86_400))
        try JSONEncoder().encode(saved).write(to: fileURL)
        server.rejectsFutureChanges = true

        let corrected = makeStore()
        await corrected.synchronize()

        XCTAssertNil(corrected.message)
        XCTAssertFalse(corrected.needsRetry)
        XCTAssertEqual(server.rows.count, 1)
    }

    func testAnUnreadableFileIsKeptAndBlocksLogging() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: fileURL)
        let store = makeStore()

        XCTAssertTrue(store.storageBlocked)
        XCTAssertFalse(store.saveFood(food()))
        await store.synchronize()
        XCTAssertEqual(try Data(contentsOf: fileURL), Data("broken".utf8))
    }
}

final class LogFoodTests: XCTestCase {
    private func history(_ foods: FoodValue...) -> FoodHistory {
        var snapshot = NutritionSnapshot()
        snapshot.merge(foods.enumerated().map { .food(log("\($0.offset)", $0.element)) })
        return FoodHistory(NutritionDay.byDate(snapshot))
    }

    private func at(_ time: String, on date: String = day) -> Date { JournalCoding.instant("\(date)T\(time):00Z") }

    private func clock(_ moment: LogMoment, now: Date) -> String {
        String(JournalCoding.timestamp(moment.instant(now: now)).prefix(16))
    }

    func testUsualFoodsPutTheMealsMostLoggedFirst() {
        let result = history(
            food("Wrap", on: "2026-12-17", kcal: 600), food("wrap", on: "2026-12-18", kcal: 640), food("Soup", on: "2026-12-19"),
            food("Oats", at: "08:00", meal: .breakfast), food(nil, kcal: 50)
        )
        XCTAssertEqual(result.usual(for: .lunch, before: day).map(\.name), ["wrap", "Soup", "Oats"])
        XCTAssertEqual(result.usual(for: .breakfast, before: day).first?.name, "Oats")
        XCTAssertEqual(result.usual(for: .lunch, before: day).first?.caloriesKcal, 640)
    }

    func testTheDayBeforeListsOnlyThatMeal() {
        let result = history(
            food("Pie", on: "2026-12-19", at: "13:00"), food("Soup", on: "2026-12-19", at: "12:00"),
            food("Oats", on: "2026-12-19", meal: .breakfast), food("Cake", on: "2026-12-18")
        )
        XCTAssertEqual(result.dayBefore(day, meal: .lunch).map(\.name), ["Soup", "Pie"])
        XCTAssertTrue(result.dayBefore("2026-12-25", meal: .lunch).isEmpty)
    }

    func testSearchNeedsEveryWordAndIgnoresAccents() {
        let result = history(food("Crème brûlée"), food("Ice cream"))
        XCTAssertEqual(result.matching("brulee creme").map(\.name), ["Crème brûlée"])
        XCTAssertEqual(result.matching(" ").count, 2)
        XCTAssertTrue(result.matching("ice tea").isEmpty)
    }

    func testChoosingAnEarlierMealMovesTheTimeButNeverIntoTheFuture() {
        let now = at("12:40")
        let known = history(food("Oats", on: "2026-12-19", at: "08:10", meal: .breakfast))
        var moment = LogMoment(date: day, today: day, timezone: "UTC", now: now)
        XCTAssertEqual(moment.meal, .lunch)
        XCTAssertEqual(clock(moment, now: now), "2026-12-20T12:40")
        XCTAssertEqual(clock(moment, now: now.addingTimeInterval(86_400)), "2026-12-20T23:59")

        moment.choose(.breakfast, usualMinute: known.usualMinute(for: .breakfast, before: day, timezone: "UTC"), now: now)
        XCTAssertEqual(clock(moment, now: now), "2026-12-20T08:10")
        moment.choose(.dinner, usualMinute: known.usualMinute(for: .dinner, before: day, timezone: "UTC"), now: now)
        XCTAssertEqual(moment.meal, .dinner)
        XCTAssertEqual(clock(moment, now: now), "2026-12-20T12:40")
        moment.choose(at("15:00"), now: now)
        XCTAssertEqual(clock(moment, now: now), "2026-12-20T12:40")
    }

    func testTheMealFollowsTheTimeUntilOneIsChosen() {
        let now = at("12:40")
        var moment = LogMoment(date: day, today: day, timezone: "UTC", now: now)
        moment.choose(at("08:30"), now: now)
        XCTAssertEqual(moment.meal, .breakfast)
        moment.choose(.snack, usualMinute: 600, now: now)
        XCTAssertEqual(clock(moment, now: now), "2026-12-20T08:30")
        moment.choose(at("12:00"), now: now)
        XCTAssertEqual(moment.meal, .snack)
    }

    func testMovingToAnotherDayNeverGoesIntoTheFuture() {
        let now = at("12:40")
        var moment = LogMoment(date: day, today: day, timezone: "UTC", now: now)
        moment.move(to: at("19:00").addingTimeInterval(-86_400), now: now)
        XCTAssertEqual(clock(moment, now: now), "2026-12-19T19:00")
        XCTAssertEqual(moment.meal, .dinner)
        XCTAssertFalse(moment.isToday)
        moment.move(to: at("08:00").addingTimeInterval(86_400), now: now)
        XCTAssertTrue(moment.isToday)
        XCTAssertEqual(clock(moment, now: now), "2026-12-20T12:40")
    }

    func testAPastDayKeepsItsDateAndAllowsLaterTimes() {
        let now = at("12:40")
        var moment = LogMoment(date: "2026-12-18", today: day, timezone: "UTC", now: now)
        XCTAssertEqual(clock(moment, now: now), "2026-12-18T12:40")
        moment.choose(.dinner, usualMinute: 19 * 60, now: now)
        XCTAssertEqual(clock(moment, now: now), "2026-12-18T19:00")
    }
}

@MainActor
final class FoodCatalogueTests: XCTestCase {
    private var requests: [URLRequest] = []

    private func catalogue(_ replies: String...) -> FoodCatalogue {
        var waiting = replies
        let reply: @MainActor (URLRequest) async throws -> Data = { [self] request in
            requests.append(request)
            return Data(waiting.removeFirst().utf8)
        }
        let connection = InsightsConnection(authStore: .signedOut, cache: nil, currentUserID: { "test" }, perform: reply)
        return FoodCatalogue(connection: connection, local: nil, loadPublic: reply)
    }

    private func items(_ request: URLRequest) -> [String: String] {
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: true)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    func testServerFoodsKeepUnknownNutrientsUnknown() async throws {
        let page = try await catalogue("""
        {"foods": [{"id": 9040, "name": "Bananas, raw", "per_100g": {"calories_kcal": 89, "protein_g": 1.1, "fat_g": null, "sodium_mg": 0}}],
         "page": 2, "has_more": true}
        """).search(.usda, for: "banana", page: 2)

        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.foods.first?.per100, [.calories: 89, .protein: 1.1, .sodium: 0])
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(requests.first?.httpBody)) as? [String: Any]
        XCTAssertEqual(requests.first?.url?.path, "/nutrition/foods/search")
        XCTAssertEqual(body?["query"] as? String, "banana")
        XCTAssertEqual(body?["page"] as? Int, 2)
    }

    func testAPortionScalesTheAmounts() async throws {
        let banana = FoundFood(id: .usda(9040), name: "Bananas, raw", per100: [:])
        let food = try await catalogue("""
        {"id": 9040, "name": "Bananas, raw", "per_100g": {"calories_kcal": 89, "protein_g": 1.09},
         "portions": [{"name": "1 NLEA serving", "grams": 126}, {"name": "1 medium, NFS", "grams": 118}]}
        """).details(of: banana)
        XCTAssertEqual(food.portions.map(\.name), ["1 medium", "1 serving"])
        var amount = FoodAmount(for: food)
        XCTAssertEqual(amount.grams, 118)
        amount.text = "2"
        let value = food.value(grams: try XCTUnwrap(amount.grams), meal: .snack)
        XCTAssertEqual(value.caloriesKcal, 210)
        XCTAssertEqual(value.proteinG, 2.6)
        XCTAssertNil(value.fatG)
        amount.measure(in: nil)
        XCTAssertEqual(amount.grams, 236)
        for bad in ["", "0", "-1", "lots", "10001"] {
            amount.text = bad
            XCTAssertNil(amount.grams, bad)
        }
    }

    func testACorrectedValueFollowsTheAmount() {
        var draft = FoundFoodDraft(FoundFood(
            id: .openFoodFacts(barcode: "1"), name: "Beans", per100: [.calories: 81, .sugar: 10],
            portions: [FoundFood.Portion(name: "1 serving", grams: 200)]
        ))
        XCTAssertEqual(draft.text(.calories), "162")
        XCTAssertEqual(draft.text(.protein), "")
        draft.correct(.sugar, "8.6")
        draft.correct(.protein, "9.4")
        XCTAssertEqual(draft.text(.sugar), "8.6")
        draft.amount.text = "2"
        XCTAssertEqual(draft.text(.sugar), "17.2")
        XCTAssertEqual(draft.text(.calories), "324")
        draft.correct(.calories, "lots")
        XCTAssertNotNil(draft.problem)
        draft.correct(.calories, "")
        XCTAssertNil(draft.problem)
        XCTAssertNil(draft.food.per100[.calories])
        XCTAssertEqual(draft.value(meal: .lunch)?.amounts[.protein], "18.8")
    }

    func testPortionsThatLoadLaterKeepCorrections() {
        let oats = FoundFood(id: .usda(1), name: "Oats", per100: [.calories: 370, .fat: 7])
        var detailed = oats
        detailed.portions = [FoundFood.Portion(name: "1 cup", grams: 80)]
        var draft = FoundFoodDraft(oats)
        draft.correct(.calories, "400")
        draft.update(detailed, isTyping: false)
        XCTAssertEqual(draft.food.portions.count, 1)
        XCTAssertEqual(draft.text(.calories), "400")
        var untouched = FoundFoodDraft(oats)
        untouched.update(detailed, isTyping: false)
        XCTAssertEqual(untouched.amount.grams, 80)
    }

    func testSomethingLoggedBeforeKeepsItsAmountsAndCanBeScaled() {
        var value = FoodValue(entryDate: "2026-12-20", loggedAt: "2026-12-20T08:10:00Z", origin: "barcode", name: "Beans", meal: .lunch)
        value.sodiumMg = 496.85
        value.fatG = 0.25
        var draft = FoundFoodDraft(FoundFood(logged: value))
        XCTAssertNil(draft.problem)
        XCTAssertFalse(draft.food.lacksDetails)
        XCTAssertEqual(draft.value(meal: .lunch)?.value(timezone: "UTC").sodiumMg, 496.85)
        XCTAssertEqual(draft.value(meal: .lunch)?.value(timezone: "UTC").fatG, 0.25)
        draft.name = "Baked beans"
        draft.amount.text = "2"
        let doubled = draft.value(meal: .lunch)?.value(timezone: "UTC")
        XCTAssertEqual(doubled?.name, "Baked beans")
        XCTAssertEqual(doubled?.fatG, 0.5)
        XCTAssertNil(doubled?.caloriesKcal)
    }

    @MainActor func testADragThatEndsOnAButtonIsNotATap() {
        let filter = DragFilter()
        var taps = 0
        for (phase, expected) in [(ScrollPhase.idle, 1), (.tracking, 2), (.interacting, 2), (.decelerating, 2), (.tracking, 3), (.idle, 4)] {
            filter.follow(phase)
            filter.tap { taps += 1 }
            XCTAssertEqual(taps, expected, "\(phase)")
        }
    }

    func testSavingALoggedFoodKeepsLongDecimals() {
        var value = FoodValue(entryDate: "2026-12-20", loggedAt: "2026-12-20T08:10:00Z", name: "Beans", meal: .lunch)
        value.proteinG = 3.123456789
        value.fatG = 1.0 / 3
        var draft = FoundFoodDraft(FoundFood(logged: value))
        XCTAssertEqual(draft.value(meal: .lunch)?.hasSameAmounts(as: value), true)
        draft.correct(.fat, "2")
        let saved = draft.value(meal: .lunch)
        XCTAssertEqual(saved?.hasSameAmounts(as: value), false)
        XCTAssertEqual(saved?.value(timezone: "UTC").proteinG, 3.123456789)
        XCTAssertEqual(saved?.value(timezone: "UTC").fatG, 2)
    }

    func testOpeningALoggedFoodKeepsItsTimeWhenTheMealChanges() {
        let value = FoodValue(entryDate: "2026-12-18", loggedAt: "2026-12-18T19:20:00Z", name: "Beans", meal: .lunch)
        var moment = LogMoment(of: value, today: "2026-12-20", timezone: "UTC")
        XCTAssertEqual(moment.meal, .lunch)
        moment.keepTime(for: .snack)
        XCTAssertEqual(moment.meal, .snack)
        XCTAssertEqual(moment.date, "2026-12-18")
        XCTAssertEqual(moment.instant(), JournalCoding.instant(value.loggedAt))
    }

    func testPackagedFoodsAreReadDespiteMessyData() async throws {
        let page = try await catalogue("""
        {"hits": [
          {"code": "1", "product_name": " Oat drink ", "brands": ["xx:oaty", "xx:Other"], "nutriments": {
             "energy-kj_100g": 209.2, "proteins_100g": "1.5", "fat_100g": 250, "sodium_100g": 0.04, "energy_unit": "kcal"}},
          {"code": "2", "brands": []},
          {"code": "3", "product_name": "No amounts"},
          {"code": "4", "product_name": "Plain", "brands": ["xx:ben-jerry-s"], "nutriments": {"fiber_100g": 2}}
        ], "page": 1, "page_count": 3}
        """).search(.openFoodFacts, for: "Oat OR (Jerry’s)", page: 1)

        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.foods.map(\.loggedName), ["Oat drink, Oaty", "Plain, Ben Jerry's"])
        XCTAssertEqual(page.foods[0].per100.mapValues { ($0 * 10).rounded() / 10 }, [.calories: 50, .protein: 1.5, .sodium: 40])
        XCTAssertEqual(page.foods[1].per100, [.fiber: 2])
        XCTAssertEqual(items(requests[0])["q"], "oat or jerrys")
    }

    func testAPackagedFoodListsItsServing() async throws {
        let found = FoundFood(id: .openFoodFacts(barcode: "1"), name: "Oat drink", per100: [:])
        let food = try await catalogue("""
        {"status": 1, "product": {"code": "1", "product_name": "Oat drink", "brands": "Oaty, Other",
         "serving_quantity": "250", "serving_quantity_unit": "ml", "nutriments": {"energy-kcal_100g": 45}}}
        """).details(of: found)
        XCTAssertEqual(food.brand, "Oaty")
        XCTAssertEqual(food.unit, "ml")
        XCTAssertEqual(food.portions, [FoundFood.Portion(name: "1 serving", grams: 250)])
        XCTAssertEqual(requests[0].url?.path, "/api/v2/product/1")
    }

    func testOnlyPunctuationIsNotSearchedFor() async throws {
        let page = try await catalogue().search(.openFoodFacts, for: "?!", page: 1)
        XCTAssertTrue(page.foods.isEmpty)
        XCTAssertTrue(requests.isEmpty)
    }

    private func everyday(_ id: Int, _ name: String) -> FoundFood { FoundFood(id: .usda(id), name: name, per100: [:]) }

    private func packaged(_ code: String, _ name: String, brand: String? = nil, kcal: Double = 90) -> FoundFood {
        FoundFood(id: .openFoodFacts(barcode: code), name: name, brand: brand, per100: [.calories: kcal])
    }

    func testThePlainestMatchComesFirstAndSourcesTakeTurns() {
        func names(_ query: String, _ everyday: [String], _ packaged: [String] = []) -> [String] {
            FoodRanking(query).merge(
                everyday: everyday.enumerated().map { self.everyday($0, $1) }, packaged: packaged.map { self.packaged($0, $0) }
            ).map(\.name)
        }
        XCTAssertEqual(
            names("banana", ["Bananas, dehydrated, or banana powder", "Banana, baked", "Bananas, raw"], ["Dried banana", "Banana chips"]),
            ["Bananas, raw", "Banana chips", "Banana, baked", "Dried banana", "Bananas, dehydrated, or banana powder"]
        )
        XCTAssertEqual(
            names("chicken breast", ["Lunchmeat, chicken breast", "Chicken breast, rotisserie", "Chicken, breast, boneless, skinless, raw"]).first,
            "Chicken, breast, boneless, skinless, raw"
        )
        XCTAssertEqual(names("snickers", ["Candy, snickers bar"], ["Snickers"]), ["Snickers", "Candy, snickers bar"])
    }

    func testTheEasiestPortionsComeFirst() {
        func order(_ food: String, kcal: Double, _ portions: KeyValuePairs<String, Double>) -> [String] {
            PortionOrder(food: food, calories: kcal).sorted(portions.map { FoundFood.Portion(name: $0, grams: $1) }).map(\.name)
        }
        XCTAssertEqual(
            order("Bananas, raw", kcal: 89, [
                "1 cup, mashed": 225, "1 cup, sliced": 150, "1 extra small (less than 6\" long)": 81, "1 large": 136,
                "1 medium (7\" to 7-7/8\" long)": 118, "1 small": 101, "1 serving": 126, "1 oz": 28, "1 banana": 126
            ]),
            ["1 medium (7\" to 7-7/8\" long)", "1 banana", "1 small", "1 large", "1 extra small (less than 6\" long)",
             "1 serving", "1 cup, mashed", "1 cup, sliced", "1 oz"]
        )
        XCTAssertEqual(order("Oil, olive", kcal: 884, ["1 cup": 216, "1 tablespoon": 13.5]), ["1 tablespoon", "1 cup"])
        XCTAssertEqual(
            order("Peanut butter", kcal: 598, ["1 single serving": 45, "1 tablespoon": 16]), ["1 tablespoon", "1 single serving"]
        )
        XCTAssertEqual(order("Milk, whole", kcal: 61, ["1 tbsp": 15, "1 quart": 976, "1 cup": 244]), ["1 cup", "1 tbsp", "1 quart"])
        XCTAssertEqual(order("Pizza, cheese", kcal: 266, ["1 pizza": 900, "1 slice": 107]), ["1 slice", "1 pizza"])
    }

    func testTenFoodsShowAtFirstAndShownRowsStayPut() async {
        var pages: [String] = []
        let results = FoodResults { source, _, page in
            pages.append("\(source.rawValue) \(page)")
            guard source == .usda else {
                return FoundFoods(foods: [self.packaged("1", "Oat bar", brand: "A"), self.packaged("2", "Oat bar", brand: "A")], hasMore: false)
            }
            let first = (page - 1) * 12
            return FoundFoods(foods: (first..<first + 12).map { self.everyday($0, "Oats \($0)") }, hasMore: page == 1)
        }
        results.search(for: "oat")
        XCTAssertEqual(results.loading.count, 2)
        await results.finishLoading()
        XCTAssertEqual(results.visible.count, 10)
        XCTAssertEqual(results.foods.count, 13)

        let shown = results.visible.map(\.id)
        results.showMore()
        await results.finishLoading()
        XCTAssertEqual(results.visible.count, 20)
        XCTAssertEqual(Array(results.visible.map(\.id).prefix(10)), shown)
        XCTAssertEqual(pages.sorted(), ["open_food_facts 1", "usda 1", "usda 2"])
        results.showMore()
        XCTAssertEqual(results.visible.count, 25)
        XCTAssertFalse(results.hasMore)
    }

    func testOneSourceStillWorksWhenTheOtherFailsAndCanBeRetried() async {
        var fails = true
        let results = FoodResults { source, _, _ in
            if source == .usda, fails { throw HTTPResponseError(statusCode: 503, code: nil) }
            return FoundFoods(foods: [source == .usda ? self.everyday(1, "Rice") : self.packaged("1", "Rice cakes")], hasMore: false)
        }
        results.search(for: "rice")
        await results.finishLoading()
        XCTAssertEqual(results.visible.map(\.name), ["Rice cakes"])
        XCTAssertEqual(Array(results.failures.keys), [.usda])
        XCTAssertFalse(results.hasMore)

        fails = false
        results.retry()
        await results.finishLoading()
        XCTAssertEqual(results.visible.map(\.name), ["Rice cakes", "Rice"])
        XCTAssertTrue(results.failures.isEmpty)

        results.search(for: "beans")
        results.clear()
        XCTAssertTrue(results.foods.isEmpty)
        XCTAssertTrue(results.loading.isEmpty)
    }

    func testRetriedFoodsComeRightAfterTheShownRows() async {
        var fails = true
        let results = FoodResults { source, _, _ in
            if source == .usda, fails { throw HTTPResponseError(statusCode: 503, code: nil) }
            let foods = source == .usda ? [self.everyday(1, "Rice")] : (0..<25).map { self.packaged("\($0)", "Rice cakes \($0)") }
            return FoundFoods(foods: foods, hasMore: false)
        }
        results.search(for: "rice")
        await results.finishLoading()
        let shown = results.visible.map(\.id)

        fails = false
        results.retry()
        XCTAssertEqual(results.visible.map(\.id), shown)
        await results.finishLoading()
        XCTAssertEqual(results.visible.map(\.id).prefix(11), shown + [.usda(1)])
        XCTAssertEqual(results.visible.count, 20)
        XCTAssertEqual(results.foods.count, 26)
    }

    func testASlowSourceDoesNotHoldUpTheOther() async throws {
        let results = FoodResults(patience: .milliseconds(10)) { source, _, _ in
            if source == .openFoodFacts { try await Task.sleep(for: .seconds(60)) }
            return FoundFoods(foods: [self.everyday(1, "Rice")], hasMore: false)
        }
        results.search(for: "rice")
        for _ in 0..<200 where results.visible.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(results.visible.map(\.name), ["Rice"])
        XCTAssertEqual(results.loading, [.openFoodFacts])
        results.clear()
    }
}
