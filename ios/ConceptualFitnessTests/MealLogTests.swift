import XCTest
@testable import ConceptualFitness

private func usda(_ id: Int, _ name: String, calories: Double = 100, protein: Double = 3,
                  portions: [FoundFood.Portion] = []) -> FoundFood {
    FoundFood(id: .usda(id), name: name, per100: [.calories: calories, .protein: protein], portions: portions)
}

final class FoodMentionTests: XCTestCase {
    private let egg = usda(1, "Egg, whole, boiled", portions: [
        .init(name: "1 large", grams: 50), .init(name: "1 cup, chopped", grams: 136)
    ])

    func testStatedWeightsAreUsedExactly() {
        for (unit, quantity, grams) in [("g", 150, 150.0), ("Grams", 150, 150), ("kg", 0.5, 500), ("oz", 4, 113), ("ml", 330, 330), ("fl oz", 8, 237)] {
            let (amount, isGuess) = FoodMention(name: "egg", quantity: quantity, unit: unit, grams: 999).amount(of: egg)
            XCTAssertEqual(amount.grams, grams, unit)
            XCTAssertNil(amount.portion)
            XCTAssertFalse(isGuess)
        }
        XCTAssertEqual(FoodMention(name: "milk", unit: "pint").statedGrams(isUK: true), 568)
        XCTAssertEqual(FoodMention(name: "milk", unit: "pints").statedGrams(isUK: false), 473)
    }

    func testPortionsAreMatchedByTheirUnit() {
        let cup = FoodMention(name: "egg", quantity: 0.5, unit: "cups", grams: 999).amount(of: egg)
        XCTAssertEqual(cup.amount.portion?.name, "1 cup, chopped")
        XCTAssertEqual(cup.amount.grams, 68)
        let whole = FoodMention(name: "boiled egg", quantity: 2, grams: 999).amount(of: egg)
        XCTAssertEqual(whole.amount.portion?.name, "1 large")
        XCTAssertEqual(whole.amount.grams, 100)
        XCTAssertFalse(whole.isGuess)
        let oil = usda(2, "Oil, olive", portions: [.init(name: "1 tablespoon", grams: 13.5)])
        XCTAssertEqual(FoodMention(name: "olive oil", quantity: 2, unit: "tbsp").amount(of: oil).amount.grams, 27)
    }

    func testAPortionOfSeveralPiecesIsDivided() {
        let fries = usda(3, "Potato, french fries", portions: [.init(name: "10 fries", grams: 80)])
        XCTAssertEqual(FoodMention(name: "fries", quantity: 15, unit: "fries").amount(of: fries).amount.grams, 120)
    }

    func testAnUnknownUnitUsesTheGuessedWeight() {
        let rice = usda(4, "Rice, cooked", portions: [.init(name: "1 cup, cooked", grams: 158)])
        for mention in [FoodMention(name: "cooked rice", unit: "bowl", grams: 220.4), FoodMention(name: "cooked rice", grams: 220.4)] {
            let (amount, isGuess) = mention.amount(of: rice)
            XCTAssertEqual(amount.grams, 220)
            XCTAssertTrue(isGuess)
        }
    }

    func testAServingIsOnlyUsedForOneOfSomething() {
        let biscuits = usda(5, "Biscuits", portions: [.init(name: "1 serving", grams: 37.5)])
        XCTAssertEqual(FoodMention(name: "biscuits").amount(of: biscuits).amount.grams, 37.5)
        XCTAssertEqual(FoodMention(name: "biscuits", quantity: 3, grams: 45).amount(of: biscuits).amount.grams, 45)
    }

    func testAnEstimateKeepsWhatWasCounted() {
        let soup = FoodMention(name: "pho", quantity: 2, unit: "bowl", grams: 1000).estimated(per100: [.calories: 40])
        XCTAssertEqual(soup.portions, [.init(name: "1 bowl", grams: 500)])
        XCTAssertEqual(soup.loggedName, "Pho")
        XCTAssertEqual(soup.origin, "estimate")
        let weighed = FoodMention(name: "pho", quantity: 300, unit: "g", grams: 300).estimated(per100: [:])
        XCTAssertEqual(weighed.portions, [])
    }

    func testAMealIsKeptOnlyWhenItIsNamed() {
        let read = MealMention(foods: [], meal: .lunch)
        XCTAssertEqual(read.trustingMeal(in: "Soup for Lunch").meal, .lunch)
        XCTAssertNil(read.trustingMeal(in: "Soup").meal)
    }
}

final class MealRankingTests: XCTestCase {
    func testFoodReadyToEatComesBeforeRawMeatAndDryGrains() {
        func best(_ query: String, _ foods: FoundFood...) -> String? { FoodRanking(query).readyToEat(foods).first?.name }
        XCTAssertEqual(best("chicken breast", usda(1, "Chicken breast, raw", protein: 22), usda(2, "Chicken breast, baked", protein: 30)), "Chicken breast, baked")
        XCTAssertEqual(best("rice", usda(1, "Rice, dry", protein: 7), usda(2, "Rice, white, cooked")), "Rice, white, cooked")
        XCTAssertEqual(best("banana", usda(1, "Banana, baked", protein: 1), usda(2, "Bananas, raw", protein: 1)), "Bananas, raw")
        XCTAssertEqual(best("raw salmon", usda(1, "Salmon, raw", protein: 20)), "Salmon, raw")
        XCTAssertNil(best("chicken curry", usda(1, "Chicken breast, baked")))
    }

    func testWordsAboutPreparationAreLeftOutOnce() {
        XCTAssertEqual(FoodRanking.withoutPreparation("Homemade cooked lentil soup"), "lentil soup")
        XCTAssertEqual(FoodRanking.withoutPreparation("lentil soup"), "")
    }
}

@MainActor
final class MealLogTests: XCTestCase {
    private var searches: [String] = []
    private var estimates: [String] = []

    private func finder(
        _ foods: [FoodMention], meal: Meal? = nil, listed: [String: [FoundFood]] = [:], searchError: (any Error)? = nil,
        estimateError: (any Error)? = nil
    ) -> MealFinder {
        MealFinder(
            read: { _ in MealMention(foods: foods, meal: meal) },
            estimate: { [self] food in
                estimates.append(food.name)
                if let estimateError { throw estimateError }
                return [.calories: 50]
            },
            search: { [self] source, query in
                searches.append("\(source.rawValue) \(query)")
                if let searchError { throw searchError }
                return listed["\(source.rawValue) \(query)"] ?? []
            },
            details: { food in
                var food = food
                food.portions = [.init(name: "1 large", grams: 50)]
                return food
            }
        )
    }

    func testListedFoodsUseTheirAmountsAndTheRestAreEstimated() async throws {
        let foods = [FoodMention(name: "boiled egg", quantity: 2), FoodMention(name: "moonberry stew", unit: "bowl", grams: 300)]
        let found = try await finder(foods, listed: ["usda boiled egg": [usda(1, "Egg, boiled", calories: 155)]]).find(.text("x"))
        XCTAssertEqual(found.items.map(\.isEstimate), [false, true])
        XCTAssertFalse(found.lookupFailed)
        let values = found.items.compactMap { $0.draft.value(meal: .lunch)?.value(timezone: "UTC", origin: $0.draft.food.origin) }
        XCTAssertEqual(values.map(\.name), ["Boiled egg", "Moonberry stew"])
        XCTAssertEqual(values.map(\.caloriesKcal), [155, 150])
        XCTAssertEqual(values.map(\.origin), ["text", "estimate"])
        XCTAssertEqual(values.map(\.isEstimate), [false, true])
        XCTAssertNil(values[1].proteinG)
        XCTAssertEqual(estimates, ["moonberry stew"])
    }

    func testBrandsAreLookedUpAsPackagedFoods() async throws {
        let oat = FoundFood(id: .openFoodFacts(barcode: "1"), name: "Oat drink", brand: "Oatly", per100: [.calories: 46])
        let found = try await finder([FoodMention(name: "oat drink", brand: "Oatly")], listed: ["open_food_facts Oatly oat drink": [oat]]).find(.text("x"))
        XCTAssertEqual(searches, ["open_food_facts Oatly oat drink"])
        XCTAssertEqual(found.items.first?.draft.food.loggedName, "Oat drink, Oatly")
    }

    func testFoodsAreEstimatedWhenNothingCanBeSearched() async throws {
        let found = try await finder([FoodMention(name: "toast", grams: 30)], searchError: URLError(.notConnectedToInternet)).find(.text("x"))
        XCTAssertTrue(found.lookupFailed)
        XCTAssertEqual(found.items.map(\.isEstimate), [true])
    }

    func testEverythingFromAPhotoIsAnEstimate() async throws {
        let foods = [FoodMention(name: "egg", quantity: 2), FoodMention(name: "moonberry stew", grams: 300)]
        let found = try await finder(foods, listed: ["usda egg": [usda(1, "Egg, boiled")]]).find(.photo(try photo()))
        XCTAssertEqual(found.items.map(\.draft.food.origin), ["photo", "photo"])
        XCTAssertEqual(found.items.map(\.isAmountGuessed), [true, true])
        XCTAssertTrue(found.items.allSatisfy { $0.draft.value(meal: .lunch)?.value(timezone: "UTC", origin: $0.origin).isEstimate == true })
    }

    func testSearchingAgainKeepsCorrections() async throws {
        var listed: [FoundFood]?
        let log = MealLog(finder: MealFinder(
            read: { _ in MealMention(foods: [FoodMention(name: "oats"), FoodMention(name: "milk")]) }, estimate: { _ in [.calories: 1] },
            search: { _, query in
                if query == "oats" { return [usda(1, "Oats")] }
                guard let listed else { throw URLError(.notConnectedToInternet) }
                return listed
            }, details: { $0 }
        ))
        log.find("oats and milk")
        await log.finish()
        XCTAssertTrue(log.lookupFailed)
        log.items[0].draft.amount.text = "40"
        listed = [usda(2, "Milk, whole")]
        log.retryLookup()
        await log.finish()
        XCTAssertFalse(log.lookupFailed)
        XCTAssertEqual(log.items.map(\.isEstimate), [false, false])
        XCTAssertEqual(log.items[0].draft.amount.text, "40")
    }

    func testLargePicturesAreMadeSmallerAndTurnedUpright() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let wide = UIGraphicsImageRenderer(size: CGSize(width: 2048, height: 1024), format: format).image { _ in }
        let sideways = UIImage(cgImage: try XCTUnwrap(wide.cgImage), scale: 1, orientation: .right)
        for image in [MealPhoto(sideways)?.image, MealPhoto(data: try XCTUnwrap(sideways.jpegData(compressionQuality: 0.5)))?.image] {
            XCTAssertEqual(image?.width, 512)
            XCTAssertEqual(image?.height, 1024)
        }
        XCTAssertNil(MealPhoto(data: Data("no".utf8)))
    }

    private func photo() throws -> MealPhoto {
        try XCTUnwrap(MealPhoto(UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10)).image { _ in }))
    }

    func testAFailedEstimateLeavesAmountsUnknown() async throws {
        let item = try await finder([FoodMention(name: "pho", grams: 400)], estimateError: MealReader.Failure.unavailable).find(.text("x")).items.first
        XCTAssertEqual(item?.draft.text(.calories), "")
        XCTAssertNil(item?.draft.problem)
    }

    func testAFailureAndAnEmptyReplyCanBeTriedAgain() async {
        let log = MealLog(finder: finder([]))
        log.find("hello")
        await log.finish()
        XCTAssertEqual(log.phase, .failed("No foods were found."))
        log.find("   ")
        XCTAssertEqual(log.phase, .failed("No foods were found."))
    }

    func testAMatchCanBeReplacedAndChosenAgain() async throws {
        let boiled = usda(1, "Egg, boiled", calories: 155), fried = usda(2, "Egg, fried", calories: 196)
        let log = MealLog(finder: finder([FoodMention(name: "egg", quantity: 2)], listed: ["usda egg": [boiled, fried]]))
        log.find("2 eggs")
        await log.finish()
        log.replace(log.items[0], with: log.items[0].others[0])
        await log.finish()
        XCTAssertEqual(log.items[0].draft.text(.calories), "196")
        XCTAssertEqual(log.items[0].others.map(\.name), ["Egg, boiled"])
        log.replace(log.items[0], with: nil)
        await log.finish()
        XCTAssertTrue(log.items[0].isEstimate)
        XCTAssertEqual(log.items[0].others.count, 2)
    }

    func testEachFoodIsSavedOnceWhenOneFails() async {
        let log = MealLog(finder: finder([FoodMention(name: "egg"), FoodMention(name: "toast")]))
        log.find("egg and toast")
        await log.finish()
        var saved: [String] = []
        var isFull = true
        func save(_ food: FoodDraft, _ origin: String) -> String? {
            if food.name == "Toast", isFull { return "No storage" }
            saved.append(food.name)
            return nil
        }
        XCTAssertEqual(log.add(meal: .lunch, save: save), "No storage")
        isFull = false
        XCTAssertNil(log.add(meal: .lunch, save: save))
        XCTAssertEqual(saved, ["Egg", "Toast"])
    }

    func testAGuessedAmountIsNoLongerAGuessOnceChanged() async throws {
        let rice = usda(1, "Rice, cooked")
        var item = try await finder([FoodMention(name: "rice", unit: "bowl", grams: 200)], listed: ["usda rice": [rice]]).find(.text("x")).items[0]
        XCTAssertTrue(item.isAmountGuessed)
        item.draft.amount.text = "250"
        XCTAssertFalse(item.isAmountGuessed)
    }
}
