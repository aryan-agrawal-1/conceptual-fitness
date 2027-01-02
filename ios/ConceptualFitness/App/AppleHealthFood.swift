import HealthKit
import OSLog

@MainActor
protocol FoodHealthStore {
    func requestAuthorization(toShare: Set<HKSampleType>, read: Set<HKObjectType>) async throws
    func canSave(_ type: HKSampleType) -> Bool
    func save(_ object: HKObject) async throws
    func deleteObjects(of type: HKSampleType, log id: String) async throws
}

extension HKHealthStore: FoodHealthStore {
    func canSave(_ type: HKSampleType) -> Bool { authorizationStatus(for: type) == .sharingAuthorized }

    func deleteObjects(of type: HKSampleType, log id: String) async throws {
        let written = HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyExternalUUID, allowedValues: [id])
        do {
            _ = try await deleteObjects(of: type, predicate: written)
        } catch let error as HKError where error.code == .errorNoData {
        }
    }
}

/// Saves food and water logged in the app to Apple Health, for people who turned that on.
///
/// Each edit deletes what was saved for the entry and saves it again. Imports already skip whatever this app wrote.
@MainActor
final class AppleHealthFood {
    static let shared = AppleHealthFood()

    static let foodTypes = AppleHealthCatalog.nutrients.map { HKQuantityType($0.identifier) }
    static let waterType = HKQuantityType(.dietaryWater)
    static let saveTypes = Set<HKSampleType>(foodTypes + [waterType])

    private let store: FoodHealthStore
    private let defaults: UserDefaults
    private let logger = Logger(subsystem: "ConceptualFitness", category: "AppleHealthFood")
    private var latest: NutritionSnapshot?
    private var lastSeen: (snapshot: NutritionSnapshot, userID: String)?
    private var worker: Task<Void, Never>?

    init(store: FoodHealthStore? = nil, defaults: UserDefaults = .standard) {
        self.store = store ?? AppleHealthSync.shared.store
        self.defaults = defaults
    }

    private func key(_ name: String, _ userID: String) -> String { "\(AppleHealthState.keyPrefix)\(userID).\(name)" }

    func isOn(userID: String) -> Bool { since(userID) != nil }

    private func since(_ userID: String) -> Date? { defaults.object(forKey: key("savesFoodSince", userID)) as? Date }

    /// The edit each entry had when it was saved, by id. Empty while an entry is only partly saved.
    private func saved(_ userID: String) -> [String: String] {
        defaults.dictionary(forKey: key("savedFood", userID)) as? [String: String] ?? [:]
    }

    private func setSaved(_ edit: String?, for id: String, _ userID: String) {
        var all = saved(userID)
        all[id] = edit
        defaults.set(all, forKey: key("savedFood", userID))
    }

    var hasPermission: Bool { Self.saveTypes.contains(where: store.canSave) }

    /// False when nothing may be saved. Apple Health only asks the first time.
    /// Asking to save without also asking to read makes it forget that reading was allowed, and the other way round.
    func askForPermission() async throws -> Bool {
        try await store.requestAuthorization(toShare: Self.saveTypes, read: AppleHealthCatalog.nutritionReadTypes)
        return hasPermission
    }

    func turnOn(userID: String, now: Date = Date()) {
        if !isOn(userID: userID) { defaults.set(now, forKey: key("savesFoodSince", userID)) }
    }

    func turnOff(userID: String) { defaults.removeObject(forKey: key("savesFoodSince", userID)) }

    /// Saves what was waiting for permission.
    func saveWaiting() async {
        if let lastSeen { await update(lastSeen.snapshot, userID: lastSeen.userID) }
    }

    func update(_ snapshot: NutritionSnapshot, userID: String) async {
        lastSeen = (snapshot, userID)
        guard isOn(userID: userID) else { return }
        latest = snapshot
        if worker == nil {
            worker = Task {
                while let next = latest {
                    latest = nil
                    await save(next, userID: userID)
                }
                worker = nil
            }
        }
        await worker?.value
    }

    private func save(_ snapshot: NutritionSnapshot, userID: String) async {
        guard let since = since(userID), hasPermission else { return }
        let saved = saved(userID)
        do {
            for (id, log) in snapshot.food where needsSaving(log, since: since, saved: saved) && canSave(log) {
                try await replace(id, with: food(log), edit: log.mutationId, userID)
            }
            for (id, log) in snapshot.water where needsSaving(log, since: since, saved: saved) && store.canSave(Self.waterType) {
                try await replace(id, with: water(log), edit: log.mutationId, userID)
            }
            for id in saved.keys where isGone(id, from: snapshot) {
                try await replace(id, with: nil, edit: nil, userID)
            }
        } catch {
            // Apple Health can't be changed while the phone is locked. The next change or opening the app tries again.
            logger.error("Saving food stopped; error=\(String(describing: type(of: error)), privacy: .public) code=\((error as NSError).code)")
        }
    }

    private func needsSaving<Value>(_ log: NutritionLog<Value>, since: Date, saved: [String: String]) -> Bool {
        guard !log.deleted, !log.isImported, log.value != nil else { return false }
        guard let edit = saved[log.id] else { return JournalCoding.instant(log.editedAt) >= since }
        return edit != log.mutationId
    }

    /// A food waits while none of its amounts may be saved.
    private func canSave(_ log: NutritionLog<FoodValue>) -> Bool {
        let amounts = amounts(log)
        return amounts.isEmpty || amounts.contains { store.canSave($0.type) }
    }

    /// An entry that was never downloaded again after a reset is unknown, not deleted.
    private func isGone(_ id: String, from snapshot: NutritionSnapshot) -> Bool {
        if let isDeleted = snapshot.food[id]?.deleted ?? snapshot.water[id]?.deleted { return isDeleted }
        return snapshot.hasSynced
    }

    private func replace(_ id: String, with object: HKObject?, edit: String?, _ userID: String) async throws {
        if saved(userID)[id] != nil {
            setSaved("", for: id, userID)
            // The food goes first, because its nutrients belong to it.
            for type in [HKCorrelationType(.food)] + Self.foodTypes + [Self.waterType]
            where type is HKCorrelationType ? Self.foodTypes.contains(where: store.canSave) : store.canSave(type) {
                try await store.deleteObjects(of: type, log: id)
            }
        } else {
            setSaved("", for: id, userID)
        }
        if let object { try await store.save(object) }
        setSaved(edit, for: id, userID)
    }

    private func amounts(_ log: NutritionLog<FoodValue>) -> [(name: String, type: HKQuantityType, quantity: HKQuantity)] {
        guard let value = log.value else { return [] }
        let amounts = [
            "calories_kcal": value.caloriesKcal, "protein_g": value.proteinG, "carbs_g": value.carbsG,
            "fat_g": value.fatG, "fiber_g": value.fiberG, "sugar_g": value.sugarG, "sodium_mg": value.sodiumMg,
        ]
        return AppleHealthCatalog.nutrients.compactMap { nutrient in
            guard let amount = amounts[nutrient.name] ?? nil else { return nil }
            return (nutrient.name, HKQuantityType(nutrient.identifier), HKQuantity(unit: nutrient.unit, doubleValue: amount))
        }
    }

    /// Nil when Apple Health has nothing to keep, such as a food with only a name.
    func food(_ log: NutritionLog<FoodValue>) -> HKObject? {
        guard let value = log.value else { return nil }
        let time = JournalCoding.instant(value.loggedAt)
        let samples = amounts(log).filter { store.canSave($0.type) }.map { amount -> HKSample in
            HKQuantitySample(
                type: amount.type, quantity: amount.quantity, start: time, end: time,
                metadata: metadata(log, part: amount.name)
            )
        }
        guard !samples.isEmpty else { return nil }
        var details = metadata(log)
        details[HKMetadataKeyFoodType] = value.displayName
        return HKCorrelation(type: HKCorrelationType(.food), start: time, end: time, objects: Set(samples), metadata: details)
    }

    func water(_ log: NutritionLog<WaterValue>) -> HKObject? {
        guard let value = log.value, store.canSave(Self.waterType) else { return nil }
        let time = JournalCoding.instant(value.loggedAt)
        return HKQuantitySample(
            type: Self.waterType,
            quantity: HKQuantity(unit: .literUnit(with: .milli), doubleValue: value.amountMl),
            start: time, end: time, metadata: metadata(log)
        )
    }

    /// Two phones on one account share Apple Health, which keeps only the newest version of each identifier.
    private func metadata<Value>(_ log: NutritionLog<Value>, part: String? = nil) -> [String: Any] {
        [
            HKMetadataKeyExternalUUID: log.id,
            HKMetadataKeySyncIdentifier: [log.id, part].compactMap(\.self).joined(separator: "."),
            HKMetadataKeySyncVersion: Int(JournalCoding.instant(log.editedAt).timeIntervalSince1970 * 1000),
            HKMetadataKeyWasUserEntered: true,
        ]
    }
}
