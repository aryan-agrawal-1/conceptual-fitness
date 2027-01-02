import HealthKit
import XCTest
@testable import ConceptualFitness

@MainActor
private final class FakeFoodHealthStore: FoodHealthStore {
    var objects: [HKObject] = []
    var denied: Set<HKSampleType> = []
    var failsToSave = false
    var saves = 0

    var asked: (save: Set<HKSampleType>, read: Set<HKObjectType>)?

    func requestAuthorization(toShare: Set<HKSampleType>, read: Set<HKObjectType>) async throws { asked = (toShare, read) }
    func canSave(_ type: HKSampleType) -> Bool { !denied.contains(type) }

    func save(_ object: HKObject) async throws {
        if failsToSave { throw HKError(.errorDatabaseInaccessible) }
        saves += 1
        objects.append(object)
    }

    func deleteObjects(of type: HKSampleType, log id: String) async throws {
        objects.removeAll { ($0 as? HKSample)?.sampleType == type && $0.metadata?[HKMetadataKeyExternalUUID] as? String == id }
    }

    var foods: [String] { objects.compactMap { ($0 as? HKCorrelation)?.metadata?[HKMetadataKeyFoodType] as? String }.sorted() }
}

@MainActor
final class AppleHealthFoodTests: XCTestCase {
    private let user = "food-user"
    private var store: FakeFoodHealthStore!
    private var defaults: UserDefaults!
    private var health: AppleHealthFood!
    private var snapshot = NutritionSnapshot()

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: "AppleHealthFoodTests")
        defaults.removePersistentDomain(forName: "AppleHealthFoodTests")
        store = FakeFoodHealthStore()
        health = AppleHealthFood(store: store, defaults: defaults)
        snapshot.hasSynced = true
    }

    private func log(_ name: String, id: String, calories: Double? = 300, protein: Double? = nil) {
        snapshot.edit(\.food, id: id, value: FoodValue(
            entryDate: "2026-12-20", loggedAt: "2026-12-20T12:30:00Z", name: name,
            caloriesKcal: calories, proteinG: protein
        ))
    }

    private func save() async { await health.update(snapshot, userID: user) }

    func testNothingIsSavedUntilItIsTurnedOnAndEarlierFoodStaysOut() async {
        log("Before", id: "a")
        await save()
        XCTAssertTrue(store.objects.isEmpty)

        health.turnOn(userID: user, now: Date(timeIntervalSinceNow: 1))
        await save()
        XCTAssertTrue(store.objects.isEmpty)
    }

    func testFoodAndWaterAreSavedOnceWithOnlyKnownAmounts() async throws {
        health.turnOn(userID: user, now: .distantPast)
        log("Soup", id: "a", protein: 12)
        snapshot.edit(\.water, id: "w", value: WaterValue(entryDate: "2026-12-20", loggedAt: "2026-12-20T12:30:00Z", amountMl: 250))
        await save()
        await save()

        XCTAssertEqual(store.saves, 2)
        let food = try XCTUnwrap(store.objects.compactMap { $0 as? HKCorrelation }.first)
        XCTAssertEqual(food.startDate, JournalCoding.instant("2026-12-20T12:30:00Z"))
        XCTAssertEqual(food.objects.count, 2)
        let protein = try XCTUnwrap(food.objects(for: HKQuantityType(.dietaryProtein)).first as? HKQuantitySample)
        XCTAssertEqual(protein.quantity.doubleValue(for: .gram()), 12)
        let water = try XCTUnwrap(store.objects.compactMap { $0 as? HKQuantitySample }.first)
        XCTAssertEqual(water.quantity.doubleValue(for: .literUnit(with: .milli)), 250)
    }

    func testEditsReplaceAndDeletionsRemove() async {
        health.turnOn(userID: user, now: .distantPast)
        log("Soup", id: "a")
        log("Bread", id: "b")
        await save()

        log("Stew", id: "a")
        snapshot.edit(\.food, id: "b", value: nil)
        await save()
        XCTAssertEqual(store.foods, ["Stew"])

        snapshot.food["a"] = nil
        await save()
        XCTAssertEqual(store.foods, [])
    }

    func testALostLocalCopyDoesNotDeleteWhatWasSaved() async {
        health.turnOn(userID: user, now: .distantPast)
        log("Soup", id: "a")
        await save()

        await health.update(NutritionSnapshot(), userID: user)

        XCTAssertEqual(store.foods, ["Soup"])
    }

    func testAnEntryThatCouldNotBeSavedIsTriedAgain() async {
        health.turnOn(userID: user, now: .distantPast)
        log("Soup", id: "a")
        store.failsToSave = true
        await save()
        XCTAssertEqual(store.foods, [])

        store.failsToSave = false
        await save()
        XCTAssertEqual(store.foods, ["Soup"])
    }

    func testImportedFoodAndAmountsWithoutPermissionStayOut() async {
        health.turnOn(userID: user, now: .distantPast)
        log("Soup", id: "a", protein: 12)
        log("Imported", id: "b")
        snapshot.food["b"]?.value?.origin = "imported"
        log("Only calories", id: "c")
        store.denied = [HKQuantityType(.dietaryEnergyConsumed)]
        await save()

        XCTAssertEqual(store.foods, ["Soup"])
    }

    func testSavingAndReadingAreAskedForTogether() async throws {
        _ = try await health.askForPermission()

        XCTAssertEqual(store.asked?.save, AppleHealthFood.saveTypes)
        XCTAssertEqual(store.asked?.read, AppleHealthCatalog.nutritionReadTypes)
    }

    func testChangesMadeWithoutPermissionAreSavedOnceItIsBack() async {
        health.turnOn(userID: user, now: .distantPast)
        log("Soup", id: "a")
        log("Bread", id: "b")
        await save()

        store.denied = AppleHealthFood.saveTypes
        log("Stew", id: "a")
        snapshot.edit(\.food, id: "b", value: nil)
        log("Rice", id: "c")
        await save()
        XCTAssertEqual(store.foods, ["Bread", "Soup"])

        store.denied = []
        await save()
        XCTAssertEqual(store.foods, ["Rice", "Stew"])
    }

    func testWaterWaitsWhileOnlyFoodMayBeSaved() async {
        health.turnOn(userID: user, now: .distantPast)
        snapshot.edit(\.water, id: "w", value: WaterValue(entryDate: "2026-12-20", loggedAt: "2026-12-20T12:30:00Z", amountMl: 250))
        store.denied = [AppleHealthFood.waterType]
        await save()
        XCTAssertEqual(store.saves, 0)

        store.denied = []
        await save()
        XCTAssertEqual(store.saves, 1)
    }

    func testTurningItOffKeepsWhatWasSaved() async {
        health.turnOn(userID: user, now: .distantPast)
        log("Soup", id: "a")
        await save()

        health.turnOff(userID: user)
        log("Stew", id: "a")
        await save()

        XCTAssertEqual(store.foods, ["Soup"])
    }

    func testWaterDeletionWaitsWhileWaterPermissionIsRevoked() async {
        health.turnOn(userID: user, now: .distantPast)
        log("Soup", id: "a")
        snapshot.edit(\.water, id: "w", value: WaterValue(entryDate: "2026-12-20", loggedAt: "2026-12-20T12:30:00Z", amountMl: 250))
        await save()
        XCTAssertEqual(store.objects.count, 2)

        store.denied = [AppleHealthFood.waterType]
        snapshot.water["w"] = nil
        await save()
        XCTAssertEqual(store.objects.count, 2)

        store.denied = []
        await save()
        XCTAssertEqual(store.objects.count, 1)
        XCTAssertEqual(store.foods, ["Soup"])
    }

    func testSaveWaitingIgnoresAnotherUsersSnapshot() async {
        health.turnOn(userID: "user-a", now: .distantPast)
        log("Soup", id: "a")
        store.denied = AppleHealthFood.saveTypes
        await health.update(snapshot, userID: "user-a")

        store.denied = []
        health.turnOn(userID: "user-b", now: .distantPast)
        await health.saveWaiting(userID: "user-b")

        XCTAssertTrue(store.objects.isEmpty)
    }
}

@MainActor
final class NutritionSavingTests: XCTestCase {
    private let path = "/connections/nutrition-saving"
    private var store: AuthStore!
    private var health: AppleHealthFood!
    private var healthStore: FakeFoodHealthStore!

    override func setUp() async throws {
        AuthStubProtocol.reset()
        let keychain = MemoryKeychain()
        keychain.refreshToken = "refresh-1"
        keychain.cacheSession(.preview, baseURL: URL(string: "http://auth.test")!)
        AuthStubProtocol.respond(
            to: "/auth/refresh", status: 200,
            body: #"{"access_token": "access-2", "refresh_token": "refresh-2", "token_type": "bearer", "expires_in": 900}"#
        )
        store = .stubbed(keychain: keychain)
        let defaults = UserDefaults(suiteName: "NutritionSavingTests")!
        defaults.removePersistentDomain(forName: "NutritionSavingTests")
        healthStore = FakeFoodHealthStore()
        health = AppleHealthFood(store: healthStore, defaults: defaults)
    }

    private func respond(_ method: String, enabled: Bool, needsPermission: Bool = false) {
        AuthStubProtocol.respond(to: "\(method) \(path)", status: 200, body: """
        {"enabled": \(enabled), "needs_permission": \(needsPermission), "waiting": 0, "refused": 0}
        """)
    }

    private func refuseWithoutPermission() {
        AuthStubProtocol.respond(to: "POST \(path)", status: 409, body: #"{"detail": {"code": "google_permission_needed"}}"#)
    }

    func testGoogleIsAskedForPermissionOnlyWhenItIsMissing() async {
        var requests = 0
        let saving = NutritionSaving(authStore: store, appleHealth: health) { requests += 1; return nil }
        respond("POST", enabled: true)
        await saving.set(true, for: .fitbit)
        XCTAssertEqual(saving.status?.enabled, true)
        XCTAssertEqual(requests, 0)

        refuseWithoutPermission()
        respond("GET", enabled: true)
        await saving.set(true, for: .fitbit)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(saving.status?.enabled, true)
        XCTAssertNil(saving.message)
    }

    func testDecliningGooglePermissionLeavesItOffAndSaysWhy() async {
        refuseWithoutPermission()
        respond("GET", enabled: false)
        let saving = NutritionSaving(authStore: store, appleHealth: health) { nil }

        await saving.set(true, for: .fitbit)

        XCTAssertEqual(saving.status?.enabled, false)
        XCTAssertNotNil(saving.message)
    }

    func testAppleHealthIsOnlyTurnedOnOnceTheServerKnows() async {
        let saving = NutritionSaving(authStore: store, appleHealth: health) { nil }
        AuthStubProtocol.respond(to: "POST \(path)", status: 503, body: "{}")
        await saving.set(true, for: .appleWatch)
        XCTAssertFalse(health.isOn(userID: "preview"))
        XCTAssertNotNil(saving.message)

        respond("POST", enabled: true)
        await saving.set(true, for: .appleWatch)
        XCTAssertTrue(health.isOn(userID: "preview"))
        XCTAssertNil(saving.message)
    }

    func testAllowingAppleHealthSavesWhatWasWaiting() async {
        var snapshot = NutritionSnapshot()
        health.turnOn(userID: "preview", now: .distantPast)
        healthStore.denied = AppleHealthFood.saveTypes
        snapshot.edit(\.water, id: "w", value: WaterValue(entryDate: "2026-12-20", loggedAt: "2026-12-20T12:30:00Z", amountMl: 250))
        await health.update(snapshot, userID: "preview")
        XCTAssertEqual(healthStore.saves, 0)

        healthStore.denied = []
        respond("POST", enabled: true)
        await NutritionSaving(authStore: store, appleHealth: health) { nil }.set(true, for: .appleWatch)
        XCTAssertEqual(healthStore.saves, 1)
    }

    func testAppleHealthStaysOffWithoutPermission() async {
        healthStore.denied = AppleHealthFood.saveTypes
        let saving = NutritionSaving(authStore: store, appleHealth: health) { nil }

        await saving.set(true, for: .appleWatch)

        XCTAssertFalse(health.isOn(userID: "preview"))
        XCTAssertEqual(AuthStubProtocol.count(path), 0)
    }

    func testAppleHealthStaysOnWhenTurningOffFailsOnServer() async {
        health.turnOn(userID: "preview", now: .distantPast)
        let saving = NutritionSaving(authStore: store, appleHealth: health) { nil }
        await saving.load(.appleWatch)
        AuthStubProtocol.respond(to: "POST \(path)", status: 503, body: "{}")

        await saving.set(false, for: .appleWatch)

        XCTAssertTrue(health.isOn(userID: "preview"))
        XCTAssertEqual(saving.status?.enabled, true)
        XCTAssertNotNil(saving.message)
    }
}
