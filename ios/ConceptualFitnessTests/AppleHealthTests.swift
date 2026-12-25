import HealthKit
import XCTest
@testable import ConceptualFitness

final class AppleHealthTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        return calendar
    }

    private func day(_ value: String) -> Date {
        ISO8601DateFormatter().date(from: "\(value)T12:00:00Z")!
    }

    func testWindowImportsFourteenDaysThenNinetyInTotal() {
        let window = AppleHealthWindow(connectedOn: day("2026-11-11"), calendar: calendar)

        XCTAssertEqual(window.dayRange(for: .current, now: day("2026-11-11"), calendar: calendar).0, "2026-10-29")
        XCTAssertEqual(window.dayRange(for: .current, now: day("2026-11-11"), calendar: calendar).1, "2026-11-11")
        XCTAssertEqual(window.dayRange(for: .historical, calendar: calendar).0, "2026-08-14")
        XCTAssertEqual(window.dayRange(for: .historical, calendar: calendar).1, "2026-10-28")
        XCTAssertNil(window.range(for: .current, calendar: calendar).end)
        XCTAssertEqual(window.range(for: .historical, calendar: calendar).end, window.currentStart)
    }

    func testQuantitySamplesUploadInServerUnits() throws {
        let type = try XCTUnwrap(AppleHealthCatalog.types.first { $0.name == "oxygen_saturation" })
        let sample = HKQuantitySample(
            type: HKQuantityType(.oxygenSaturation),
            quantity: HKQuantity(unit: .percent(), doubleValue: 0.97),
            start: day("2026-11-10"),
            end: day("2026-11-10")
        )

        let upload = try XCTUnwrap(AppleHealthEncoder.upload(for: sample, type: type))

        XCTAssertEqual(upload.value, 0.97)
        XCTAssertEqual(upload.unit, "%")
        XCTAssertEqual(upload.id, sample.uuid.uuidString)
        XCTAssertTrue(upload.start.hasPrefix("2026-11-10T12:00:00"))
    }

    func testSleepStagesUploadTheirCategoryValue() throws {
        let type = try XCTUnwrap(AppleHealthCatalog.types.first { $0.name == "sleep" })
        let sample = HKCategorySample(
            type: HKCategoryType(.sleepAnalysis),
            value: HKCategoryValueSleepAnalysis.asleepDeep.rawValue,
            start: day("2026-11-10"),
            end: day("2026-11-10").addingTimeInterval(1800)
        )

        let upload = try XCTUnwrap(AppleHealthEncoder.upload(for: sample, type: type))

        XCTAssertEqual(upload.categoryValue, 4)
        XCTAssertNil(upload.value)
    }

    func testSleepUploadsTheTimezoneItWasRecordedIn() throws {
        let type = try XCTUnwrap(AppleHealthCatalog.types.first { $0.name == "sleep" })
        let night = HKCategorySample(
            type: HKCategoryType(.sleepAnalysis),
            value: HKCategoryValueSleepAnalysis.asleepCore.rawValue,
            start: day("2026-11-10"),
            end: day("2026-11-10").addingTimeInterval(1800),
            metadata: [HKMetadataKeyTimeZone: "Asia/Tokyo", "Other": "private"]
        )

        let upload = try XCTUnwrap(AppleHealthEncoder.upload(for: night, type: type))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(upload)) as? [String: Any])

        XCTAssertEqual(json["metadata"] as? [String: String], ["HKTimeZone": "Asia/Tokyo"])
    }

    func testBatchesEncodeTheServerFieldNames() throws {
        let batch = DeviceBatchUpload(
            dataType: "HKQuantityTypeIdentifierHeartRate", phase: "current",
            rangeStart: "2026-10-29", rangeEnd: "2026-11-11", samples: [], deletedIDs: ["A"],
            anchor: nil, final: true
        )

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(batch)) as? [String: Any])

        XCTAssertEqual(Set(json.keys), ["data_type", "phase", "range_start", "range_end", "samples", "deleted_ids", "final"])
    }

    func testWorkoutNamesUseTheServerVocabulary() {
        XCTAssertEqual(AppleHealthEncoder.activityName(.traditionalStrengthTraining), "traditional_strength_training")
        XCTAssertEqual(AppleHealthEncoder.activityName(.highIntensityIntervalTraining), "high_intensity_interval_training")
        XCTAssertEqual(AppleHealthEncoder.activityName(.archery), "other")
    }

    func testProgressReportsEachTypeUntilHistoryIsComplete() {
        let window = AppleHealthWindow(connectedOn: day("2026-11-11"), calendar: calendar)
        var progress = AppleHealthProgress()
        progress.completed = ["HKWorkoutTypeIdentifier"]

        let partial = progress.backfillStatus(window: window, failedType: "HKQuantityTypeIdentifierHeartRate")

        XCTAssertEqual(partial.completedSources, 1)
        XCTAssertEqual(partial.totalSources, 17)
        XCTAssertEqual(partial.status, "failed")
        XCTAssertEqual(partial.sources.first { $0.dataType == "heart_rate" }?.status, "failed")

        progress.completed = Set(AppleHealthCatalog.types.map(\.identifier))
        XCTAssertEqual(progress.backfillStatus(window: window, failedType: nil).status, "complete")
    }

    private func nutrient(_ type: HKQuantityTypeIdentifier, _ amount: Double, _ unit: HKUnit) -> HKQuantitySample {
        HKQuantitySample(type: HKQuantityType(type), quantity: HKQuantity(unit: unit, doubleValue: amount),
                         start: day("2026-12-20"), end: day("2026-12-20"))
    }

    func testAFoodUploadsItsNameAndNutrientsInServerUnits() throws {
        let type = try XCTUnwrap(AppleHealthCatalog.types.first { $0.name == "food" })
        let meal = HKCorrelation(
            type: HKCorrelationType(.food), start: day("2026-12-20"), end: day("2026-12-20"),
            objects: [
                nutrient(.dietaryEnergyConsumed, 420, .kilocalorie()),
                nutrient(.dietarySodium, 0.6, .gram()),
                nutrient(.dietaryCaffeine, 0.1, .gram()),
            ],
            metadata: [HKMetadataKeyFoodType: "Soup", "Other": "private"]
        )

        let upload = try XCTUnwrap(AppleHealthEncoder.upload(for: meal, type: type))

        XCTAssertEqual(Set(try XCTUnwrap(upload.nutrients).keys), ["calories_kcal", "sodium_mg"])
        XCTAssertEqual(upload.nutrients?["calories_kcal"], 420)
        XCTAssertEqual(try XCTUnwrap(upload.nutrients?["sodium_mg"]), 600, accuracy: 0.001)
        XCTAssertEqual(upload.metadata, ["HKFoodType": "Soup"])
        XCTAssertNil(upload.standalone)
    }

    func testADrinkSavedAsAFoodIsNotUploadedAsAnEmptyFood() throws {
        let type = try XCTUnwrap(AppleHealthCatalog.types.first { $0.name == "food" })
        let drink = HKCorrelation(
            type: HKCorrelationType(.food), start: day("2026-12-20"), end: day("2026-12-20"),
            objects: [nutrient(.dietaryWater, 250, .literUnit(with: .milli))]
        )

        XCTAssertNil(AppleHealthEncoder.upload(for: drink, type: type))
    }

    func testANutrientSavedOnItsOwnIsMarkedStandalone() throws {
        let type = try XCTUnwrap(AppleHealthCatalog.types.first { $0.name == "food" })

        let upload = try XCTUnwrap(AppleHealthEncoder.upload(for: nutrient(.dietaryProtein, 12, .gram()), type: type))

        XCTAssertEqual(upload.nutrients, ["protein_g": 12])
        XCTAssertEqual(upload.standalone, true)
    }

    func testReadPermissionNeverAsksForAFoodItself() {
        XCTAssertFalse(AppleHealthCatalog.readTypes.contains { $0 is HKCorrelationType })
        XCTAssertEqual(AppleHealthCatalog.nutritionReadTypes.count, 8)
    }

    func testImportsFinishWithoutNutritionUntilItIsAllowed() {
        let defaults = UserDefaults(suiteName: "AppleHealthTests")!
        defaults.removePersistentDomain(forName: "AppleHealthTests")
        let state = AppleHealthState(userID: "one", defaults: defaults)
        AppleHealthCatalog.types(includingNutrition: false).forEach { state.markHistoryComplete($0.identifier) }
        let window = AppleHealthWindow(connectedOn: day("2026-11-11"), calendar: calendar)

        XCTAssertEqual(state.progress.backfillStatus(window: window, failedType: nil).status, "complete")

        state.setNutritionRequested(true)
        XCTAssertEqual(state.progress.backfillStatus(window: window, failedType: nil).status, "running")
    }

    func testStateRemembersAnchorsAndCompletionPerUser() {
        let defaults = UserDefaults(suiteName: "AppleHealthTests")!
        defaults.removePersistentDomain(forName: "AppleHealthTests")
        let first = AppleHealthState(userID: "one", defaults: defaults)
        let second = AppleHealthState(userID: "two", defaults: defaults)

        first.markHistoryComplete("HKWorkoutTypeIdentifier")
        first.addReceived(3)

        XCTAssertEqual(first.progress.completed, ["HKWorkoutTypeIdentifier"])
        XCTAssertTrue(second.progress.completed.isEmpty)
        XCTAssertEqual(first.samplesReceived, 3)
        XCTAssertEqual(second.samplesReceived, 0)
        XCTAssertEqual(first.window(now: day("2026-11-11")), first.window(now: day("2026-12-25")))
    }
}
