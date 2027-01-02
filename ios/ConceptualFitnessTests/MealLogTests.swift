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
        let whole = FoodMention(name: "boiled egg", quantity: 2, grams: 150).amount(of: egg)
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

    private func checked(_ text: String, _ names: String..., meal: Meal? = nil) -> MealMention {
        MealMention(foods: names.map { FoodMention(name: $0, grams: 150) }, meal: meal).checked(against: text)
    }

    func testAMealIsKeptOnlyWhenItIsNamed() {
        XCTAssertEqual(checked("Soup for Lunch", meal: .lunch).meal, .lunch)
        XCTAssertNil(checked("Soup", meal: .lunch).meal)
        XCTAssertNil(checked("Skipped breakfast, just a black coffee", meal: .breakfast).meal)
    }

    func testInventedFoodsAreDropped() {
        XCTAssertEqual(checked("nothing today", "cooked rice", "apple").foods, [])
        XCTAssertEqual(checked("a protien shake and 2 bannanas", "protein shake", "banana", "cooked rice").foods.map(\.name), ["protein shake", "banana"])
        XCTAssertEqual(checked("spag bol", "spaghetti bolognese").foods.count, 1)
    }

    func testAnAmountLeftInTheNameIsCounted() {
        let meal = checked("two eggs, half an avocado, a couple of figs, medium fries and half fat milk",
                           "two eggs", "half an avocado", "a couple of figs", "medium fries", "half fat milk").foods
        XCTAssertEqual(meal.map(\.name), ["eggs", "avocado", "figs", "fries", "half fat milk"])
        XCTAssertEqual(meal.map(\.quantity), [2, 0.5, 2, 1, 1])
        XCTAssertEqual(meal.map(\.grams), [300, 75, 300, 150, 150])
        XCTAssertEqual(meal.map(\.unit), ["", "", "", "medium", ""])
        let counted = MealMention(foods: [FoodMention(name: "two eggs", quantity: 2, grams: 100)]).checked(against: "two eggs").foods
        XCTAssertEqual(counted, [FoodMention(name: "eggs", quantity: 2, grams: 100)])
    }

    func testCountsTheModelMissesComeFromTheDescription() {
        let yoghurt = MealMention(foods: [FoodMention(name: "yoghurt", unit: "cup", grams: 200)]).checked(against: "1/2 cup of yoghurt").foods[0]
        XCTAssertEqual([yoghurt.quantity, yoghurt.grams], [0.5, 100])
        XCTAssertEqual(checked("a couple of glasses of wine", "wine").foods.first?.quantity, 2)
        let sushi = MealMention(foods: [FoodMention(name: "sushi", unit: "plate", grams: 350)]).checked(against: "about 8 pieces of sushi").foods[0]
        XCTAssertEqual([sushi.quantity, sushi.grams], [8, 350])
        XCTAssertEqual(sushi.unit, "piece")
        XCTAssertEqual(checked("sushi, about 8 pieces, and edamame", "sushi", "edamame").foods.map(\.quantity), [8, 1])
        let plate = MealMention(foods: [FoodMention(name: "sushi", unit: "piece", grams: 350)]).checked(against: "8 pieces of sushi").foods[0]
        XCTAssertEqual([plate.quantity, plate.grams], [8, 350])
        XCTAssertEqual(checked("salmon, 120g, and peas", "salmon", "peas").foods.map { $0.statedGrams() }, [120, nil])
        XCTAssertNil(checked("salmon, 120g beans", "salmon").foods.first?.statedGrams())
    }

    func testACupIsNotReadAsAPlate() {
        let rice = MealMention(foods: [FoodMention(name: "rice", unit: "plate", grams: 350)])
        for (text, quantity) in [("a cup of rice", 1.0), ("half a cup of rice", 0.5), ("2 cups of rice", 2)] {
            let food = rice.checked(against: text).foods[0]
            XCTAssertEqual(food.unit, "cup")
            XCTAssertEqual([food.quantity, food.grams], [quantity, quantity * 200])
        }
    }

    func testAPieceFarFromTheGuessIsNotTrusted() {
        let broccoli = usda(6, "Broccoli, raw", portions: [.init(name: "1 piece", grams: 10)])
        let (amount, isGuess) = FoodMention(name: "broccoli", unit: "serving", grams: 100).amount(of: broccoli)
        XCTAssertEqual(amount.grams, isGuess ? 100 : 10)
        XCTAssertTrue(isGuess)
    }

    func testWeightsComeFromTheDescription() {
        let meal = checked("150g grilled chicken breast, rice and 1.5 oz cheese", "grilled chicken breast", "rice", "cheese").foods
        XCTAssertEqual(meal.map { $0.statedGrams() }, [150, nil, 1.5 * 28.35])
        XCTAssertEqual(checked("Oatly barista 200ml", "Oatly barista").foods.first?.statedGrams(), 200)
        XCTAssertEqual(checked("2 x 30g ham slices", "ham").foods.first?.statedGrams(), 60)
        let invented = MealMention(foods: [FoodMention(name: "milk", quantity: 1, unit: "ml", grams: 1)]).checked(against: "milk")
        XCTAssertNil(invented.foods.first?.statedGrams())
        XCTAssertNil(checked("3 grapes", "grapes").foods.first?.statedGrams())
    }

    func testMilkInTeaIsASplashNotACup() {
        let withTea = MealMention(foods: [
            FoodMention(name: "tea", quantity: 1, unit: "cup", grams: 200),
            FoodMention(name: "milk", quantity: 1, unit: "cup", grams: 200)
        ]).checked(against: "a cup of tea with milk")
        XCTAssertEqual(withTea.foods[1].unit, "splash")
        XCTAssertEqual(withTea.foods[1].grams, 30)

        let inTea = MealMention(foods: [
            FoodMention(name: "milk", quantity: 1, unit: "cup", grams: 200)
        ]).checked(against: "milk in tea")
        XCTAssertEqual(inTea.foods[0].unit, "splash")
        XCTAssertEqual(inTea.foods[0].grams, 30)

        let separateGlass = MealMention(foods: [
            FoodMention(name: "tea", quantity: 1, unit: "cup", grams: 200),
            FoodMention(name: "milk", quantity: 1, unit: "glass", grams: 250)
        ]).checked(against: "a cup of tea and a glass of milk")
        XCTAssertEqual(separateGlass.foods[1].unit, "glass")
        XCTAssertEqual(separateGlass.foods[1].grams, 250)

        let weighed = MealMention(foods: [
            FoodMention(name: "coffee", quantity: 1, unit: "cup", grams: 200),
            FoodMention(name: "oat milk", quantity: 1, unit: "cup", grams: 200)
        ]).checked(against: "coffee and 150ml oat milk")
        XCTAssertEqual(weighed.foods[1].statedGrams(), 150)
    }

    func testPlateOfScrambledEggsAndPizzaSlicesUseRealisticWeights() {
        let eggs = MealMention(foods: [
            FoodMention(name: "scrambled eggs", quantity: 1, unit: "", grams: 50)
        ]).checked(against: "a plate of scrambled eggs")
        XCTAssertEqual(eggs.foods[0].unit, "plate")
        XCTAssertEqual(eggs.foods[0].grams, 180)

        let pizza = MealMention(foods: [
            FoodMention(name: "pizza", quantity: 3, unit: "slice", grams: 450)
        ]).checked(against: "three slices of pizza")
        XCTAssertEqual(pizza.foods[0].unit, "slice")
        XCTAssertEqual(pizza.foods[0].quantity, 3)
        XCTAssertEqual(pizza.foods[0].grams, 330)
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

    func testTheTypicalVersionComesFirst() {
        func best(_ query: String, _ foods: String...) -> String? {
            FoodRanking(query).readyToEat(foods.enumerated().map { usda($0, $1) }).first?.name
        }
        XCTAssertEqual(best("eggs", "Egg, Benedict", "Egg, whole, cooked, NS as to cooking method"), "Egg, whole, cooked, NS as to cooking method")
        XCTAssertEqual(best("grilled chicken breast", "Chicken breast, grilled with sauce, skin eaten", "Chicken breast, grilled without sauce, skin not eaten"),
                       "Chicken breast, grilled without sauce, skin not eaten")
    }

    func testBritishNamesAreSearchedAsTheUSDANamesThem() {
        for (name, usda) in [("crisps", "potato chips"), ("white toast", "white bread toasted"), ("Flat white", "coffee latte"),
                             ("French toast", "French toast"), ("banana", "banana")] {
            XCTAssertEqual(FoodRanking.usdaName(name, isUK: true), usda)
        }
        XCTAssertEqual(FoodRanking.usdaName("chips", isUK: false), "chips")
        XCTAssertEqual(FoodRanking.usdaName("chips", isUK: true), "french fries")
    }

    func testPackagedFoodsNeedTheirNameOrBrandToBeNamed() {
        let barista = FoundFood(id: .openFoodFacts(barcode: "1"), name: "Barista edition", brand: "Oatly", per100: [:])
        let bar = FoundFood(id: .openFoodFacts(barcode: "2"), name: "Chocolate barista bar", brand: "Acme", per100: [:])
        XCTAssertEqual(FoodRanking("oatly barista").packaged([barista]), [barista])
        XCTAssertEqual(FoodRanking("barista").packaged([bar]), [])
        let rice = FoundFood(id: .openFoodFacts(barcode: "3"), name: "Rice", brand: "Acme", per100: [:])
        XCTAssertEqual(FoodRanking("rice").packaged([rice]), [rice])
        XCTAssertEqual(FoodRanking("rice").packaged([rice], needsBrand: true), [])
        let riceBrand = FoundFood(id: .openFoodFacts(barcode: "9"), name: "Rice", brand: "Al Waza Rice", per100: [:])
        XCTAssertEqual(FoodRanking("rice").packaged([riceBrand], needsBrand: true), [])
        XCTAssertEqual(FoodRanking("al waza rice").packaged([riceBrand], needsBrand: true), [riceBrand])
        let cola = FoundFood(id: .openFoodFacts(barcode: "10"), name: "Coca-Cola", brand: "Coca-Cola, Coke", per100: [:])
        XCTAssertEqual(FoodRanking("coca cola").packaged([cola], needsBrand: true), [cola])
    }

    func testWordsAboutPreparationAreLeftOutOnce() {
        XCTAssertEqual(FoodRanking.withoutPreparation("Homemade cooked lentil soup"), "lentil soup")
        XCTAssertEqual(FoodRanking.withoutPreparation("lentil soup"), "")
        XCTAssertEqual(FoodRanking.withoutModifiers("sourdough bread toasted"), "sourdough bread")
    }

    func testPlainFoodsBeatDerivedProducts() {
        func best(_ query: String, _ foods: String...) -> String? {
            FoodRanking(query).readyToEat(foods.enumerated().map { usda($0, $1) }).first?.name
        }
        XCTAssertEqual(best("rice", "Rice milk", "Rice, white, cooked"), "Rice, white, cooked")
        XCTAssertEqual(best("salmon", "Salmon salad", "Salmon, baked or broiled"), "Salmon, baked or broiled")
        XCTAssertEqual(best("pizza", "Dessert pizza", "Pizza, cheese, regular crust"), "Pizza, cheese, regular crust")
        XCTAssertEqual(best("butter", "Almond butter", "Butter, salted"), "Butter, salted")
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
        let found = try await finder(foods, listed: ["usda boiled egg": [usda(1, "Egg, boiled", calories: 155)]]).find(.text("eggs and stew"))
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

    func testFoodsTheUSDADoesNotListAreLookedUpAsPackaged() async throws {
        let oat = FoundFood(id: .openFoodFacts(barcode: "1"), name: "Oat drink", brand: "Oatly", per100: [.calories: 46])
        let found = try await finder([FoodMention(name: "Oatly oat drink")], listed: ["open_food_facts Oatly oat drink": [oat]]).find(.text("x Oatly"))
        XCTAssertEqual(searches, ["usda Oatly oat drink", "open_food_facts Oatly oat drink"])
        XCTAssertEqual(found.items.first?.match?.id, oat.id)
        XCTAssertEqual(found.items.first?.match?.loggedName, "Oat drink, Oatly")
    }

    func testFoodsAreEstimatedWhenNothingCanBeSearched() async throws {
        let found = try await finder([FoodMention(name: "toast", grams: 30)], searchError: URLError(.notConnectedToInternet)).find(.text("toast"))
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

    func testAPartThatWasPassedOverIsReadAgain() async throws {
        var read: [String] = []
        let finder = MealFinder(
            read: { input in
                if case .text(let text) = input { read.append(text) }
                return MealMention(foods: read.count == 1 ? [FoodMention(name: "sandwich")] : [FoodMention(name: "orange juice"), FoodMention(name: "apple")])
            },
            estimate: { _ in [:] }, search: { _, _ in [] }, details: { $0 }
        )
        let found = try await finder.find(.text("For lunch, a sandwich and an orange juice, but no cake"))
        XCTAssertEqual(read, ["For lunch, a sandwich and an orange juice, but no cake", "an orange juice"])
        XCTAssertEqual(found.items.map(\.mention.name), ["sandwich", "orange juice"])
    }

    func testAFailedEstimateLeavesAmountsUnknown() async throws {
        let item = try await finder([FoodMention(name: "pho", grams: 400)], estimateError: MealReader.Failure.unavailable).find(.text("pho")).items.first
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
        var item = try await finder([FoodMention(name: "rice", unit: "bowl", grams: 200)], listed: ["usda rice": [rice]]).find(.text("rice")).items[0]
        XCTAssertTrue(item.isAmountGuessed)
        item.draft.amount.text = "250"
        XCTAssertFalse(item.isAmountGuessed)
    }

    func testHistoryMatchesPreviouslyLoggedFoodsWithoutExplicitWeight() async throws {
        var shake = FoodValue(entryDate: "2026-12-20", loggedAt: "2026-12-20T08:00:00Z", origin: "manual", name: "Protein shake", meal: .breakfast)
        shake.caloriesKcal = 180
        shake.proteinG = 30
        let day = NutritionDay(food: [NutritionLog(id: "1", editedAt: "2026-12-20T08:00:00Z", mutationId: "m1", value: shake)])
        let history = FoodHistory(["2026-12-20": day])
        var mealFinder = finder([FoodMention(name: "protein shake", quantity: 2)])
        mealFinder.history = history
        let found = try await mealFinder.find(.text("2 protein shakes"))
        XCTAssertEqual(found.items.first?.match?.id, .logged)
        XCTAssertEqual(found.items.first?.draft.text(.calories), "360")
        XCTAssertEqual(searches, [])
    }

    func testUnmatchedDishUsesIngredientDecompositionBeforeRawEstimate() async throws {
        let paneer = FoundFood(id: .usda(1), name: "Cheese, paneer", per100: [.calories: 300, .protein: 18, .carbs: 2, .fat: 24])
        let sauce = FoundFood(id: .usda(2), name: "Tomato sauce", per100: [.calories: 50, .protein: 2, .carbs: 8, .fat: 1])
        var mealFinder = finder(
            [FoodMention(name: "paneer curry", grams: 200)],
            listed: ["usda paneer": [paneer], "usda tomato sauce": [sauce]]
        )
        mealFinder.decompose = { _ in
            [IngredientEstimate(name: "paneer", grams: 100), IngredientEstimate(name: "tomato sauce", grams: 100)]
        }
        let found = try await mealFinder.find(.text("paneer curry"))
        XCTAssertEqual(found.items.first?.isEstimate, true)
        XCTAssertEqual(found.items.first?.draft.text(.calories), "350")
        XCTAssertEqual(estimates, [])
    }

    func testBundledFoodDatabaseMatchesEverydayUKAndUSFoods() async throws {
        let db = LocalFoodDatabase.bundled
        XCTAssertTrue(db.isAvailable)
        let cases = [
            "cheddar cheese", "baked beans", "scrambled eggs", "pizza", "spaghetti bolognese",
            "chicken tikka masala", "oat milk", "flat white", "sourdough toast", "semi skimmed milk",
            "black coffee", "greek yogurt", "avocado", "salmon", "sausage roll", "crumpet",
            "porridge", "banana", "boiled egg", "rice", "butter", "olive oil", "peanut butter",
            "chicken breast", "cottage cheese", "lentil soup", "hummus", "falafel", "naan", "paneer"
        ]
        var matched = 0
        for name in cases {
            let single = MealFinder(
                read: { _ in MealMention(foods: [FoodMention(name: name)]) },
                estimate: { _ in [:] },
                search: { source, query in
                    guard source == .usda else { return [] }
                    return db.search(for: query, page: 1).foods
                },
                details: { $0 }
            )
            let result = try await single.find(.text(name))
            if let item = result.items.first, !item.isEstimate {
                matched += 1
            } else {
                XCTFail("Expected bundled database match for \(name)")
            }
        }
        XCTAssertEqual(matched, cases.count)

        func lookup(_ mention: FoodMention, text: String) async throws -> MealItem {
            let single = MealFinder(
                read: { _ in MealMention(foods: [mention]) },
                estimate: { _ in [:] },
                search: { source, query in
                    guard source == .usda else { return [] }
                    return db.search(for: query, page: 1).foods
                },
                details: { $0 }
            )
            let found = try await single.find(.text(text))
            return try XCTUnwrap(found.items.first)
        }

        let cheddar = try await lookup(FoodMention(name: "cheddar cheese", quantity: 100, unit: "g", grams: 100), text: "100g cheddar cheese")
        let cheddarKcal = try XCTUnwrap(cheddar.match?.per100[.calories])
        XCTAssertTrue((380...440).contains(cheddarKcal), "cheddar kcal=\(cheddarKcal)")

        let beans = try await lookup(FoodMention(name: "baked beans", quantity: 100, unit: "g", grams: 100), text: "100g baked beans")
        let beansKcal = try XCTUnwrap(beans.match?.per100[.calories])
        XCTAssertTrue((75...130).contains(beansKcal), "baked beans kcal=\(beansKcal)")

        let pizza = try await lookup(FoodMention(name: "pizza", quantity: 3, unit: "slice", grams: 450), text: "three slices of pizza")
        let pizzaGrams = try XCTUnwrap(pizza.draft.amount.grams)
        XCTAssertTrue((250...370).contains(pizzaGrams), "pizza grams=\(pizzaGrams)")

        let scrambled = try await lookup(FoodMention(name: "scrambled eggs", quantity: 1, unit: "", grams: 50), text: "a plate of scrambled eggs")
        let scrambledGrams = try XCTUnwrap(scrambled.draft.amount.grams)
        XCTAssertEqual(scrambledGrams, 180)

        let twoEggs = try await lookup(FoodMention(name: "eggs", quantity: 2, unit: "", grams: 100), text: "two eggs")
        let twoEggsGrams = try XCTUnwrap(twoEggs.draft.amount.grams)
        XCTAssertTrue((90...120).contains(twoEggsGrams), "two eggs grams=\(twoEggsGrams) match=\(twoEggs.match?.name ?? "")")
    }

    func testPhotoPostCheckScalesSplitMainDishAndDeduplicates() {
        let bolognese = MealMention(foods: [
            FoodMention(name: "pasta", quantity: 1, unit: "serving", grams: 350),
            FoodMention(name: "meat sauce", quantity: 1, unit: "serving", grams: 350),
            FoodMention(name: "pasta", quantity: 1, unit: "serving", grams: 350)
        ]).checkedForPhoto(subject: "spaghetti bolognese")
        XCTAssertEqual(bolognese.foods.count, 2)
        let total = bolognese.foods.compactMap(\.grams).reduce(0, +)
        XCTAssertEqual(total, 450)

        let breakfast = MealMention(foods: [
            FoodMention(name: "egg", quantity: 2, unit: "", grams: 100),
            FoodMention(name: "sausage", quantity: 2, unit: "", grams: 120),
            FoodMention(name: "toast", quantity: 2, unit: "slice", grams: 72),
            FoodMention(name: "coffee", quantity: 1, unit: "mug", grams: 250)
        ]).checkedForPhoto(subject: "breakfast")
        XCTAssertEqual(breakfast.foods.compactMap(\.grams), [100, 120, 72, 250])
    }

    func testPhotoTextSummaryDetectsShopShelvesAndExtractsPackagingHints() {
        let shelf = PhotoTextSummary(lines: [
            "Cadbury Dairy Milk", "£1.50", "£1.25/100g", "Lindt", "£2.75", "Clubcard Price"
        ])
        XCTAssertTrue(shelf.isShopShelf)
        XCTAssertNil(shelf.packagingHint)

        let bar = PhotoTextSummary(lines: ["Oatly", "Barista Edition", "Oat Drink"])
        XCTAssertFalse(bar.isShopShelf)
        XCTAssertEqual(bar.packagingHint, "Oatly, Barista Edition, Oat Drink")
    }
}
