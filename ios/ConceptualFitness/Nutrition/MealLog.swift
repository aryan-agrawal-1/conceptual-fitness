import Foundation
import OSLog

/// One food of a meal, which can still be corrected.
struct MealItem: Identifiable {
    let id = UUID()
    let mention: FoodMention
    /// How the meal was logged, which a food keeps when its match changes.
    let origin: String
    var draft: FoundFoodDraft
    /// The listed food its amounts come from, or nil when they are an estimate.
    var match: FoundFood?
    var others: [FoundFood] = []
    /// True until the amount is changed by hand, when nobody said how much it was.
    var guessedAmount: FoodAmount?

    var isEstimate: Bool { match == nil }
    var isAmountGuessed: Bool { guessedAmount == draft.amount }

    init(_ mention: FoodMention, match: FoundFood, others: [FoundFood] = [], origin: String) {
        self.mention = mention
        self.origin = origin
        self.others = others
        var food = match
        food.origin = origin
        // The plain name is easier to find again than "Rice, white, cooked, NFS".
        food.name = mention.title
        // A brand that was said is in the name already, and one that was not said would be wrong.
        food.brand = nil
        draft = FoundFoodDraft(food)
        self.match = match
        measure()
    }

    init(_ mention: FoodMention, estimate: FoundFood, others: [FoundFood] = [], origin: String) {
        self.mention = mention
        self.origin = origin
        self.others = others
        draft = FoundFoodDraft(estimate)
        measure()
    }

    private mutating func measure() {
        let (amount, isGuess) = mention.amount(of: draft.food)
        draft.amount = amount
        // Nobody weighs a picture.
        guessedAmount = isGuess || origin == "photo" ? amount : nil
    }
}

/// Turns what someone had into foods with amounts: the model reads it, the food lists are searched, and the model
/// estimates only what is not listed.
@MainActor
struct MealFinder {
    struct Found {
        var items: [MealItem]
        var meal: Meal?
        /// True when foods were estimated because the lists could not be searched.
        var lookupFailed = false
    }

    private struct Matches {
        var foods: [FoundFood] = []
        var failed = false
    }

    static let mostOthers = 5
    let read: @MainActor (MealInput) async throws -> MealMention
    /// Amounts per 100 g of a food.
    let estimate: @MainActor (FoodMention) async throws -> [Nutrient: Double]
    var decompose: @MainActor (FoodMention) async throws -> [IngredientEstimate] = { _ in [] }
    var history = FoodHistory()
    let search: @MainActor (FoodCatalogue.Source, String) async throws -> [FoundFood]
    let details: @MainActor (FoundFood) async throws -> FoundFood
    private static let logger = Logger(subsystem: "ConceptualFitness", category: "MealLog")

    /// Asks once more about any part the model passed over.
    private func readAll(_ text: String) async throws -> MealMention {
        var meal = try await read(.text(text)).checked(against: text)
        guard !meal.foods.isEmpty, let missed = MealText(text).missed(by: meal.foods.map(\.name)) else { return meal }
        do {
            meal.foods += try await read(.text(missed)).checked(against: missed).foods
        } catch {
            // The foods that were read are still worth showing.
            try Task.checkCancellation()
        }
        return meal
    }

    func find(_ input: MealInput) async throws -> Found {
        let meal = switch input {
        case .text(let text): try await readAll(text)
        case .photo: try await read(input)
        }
        return try await lookUp(meal, origin: input.origin)
    }

    private func lookUp(_ meal: MealMention, origin: String) async throws -> Found {
        let matches = await withTaskGroup(of: (Int, Matches).self) { group in
            for (index, mention) in meal.foods.enumerated() {
                group.addTask { @MainActor in (index, await self.matches(for: mention)) }
            }
            return await group.reduce(into: [Int: Matches]()) { $0[$1.0] = $1.1 }
        }
        var found = Found(items: [], meal: meal.meal)
        for (index, mention) in meal.foods.enumerated() {
            try Task.checkCancellation()
            let matches = matches[index] ?? Matches()
            if let best = matches.foods.first {
                found.items.append(MealItem(mention, match: best, others: Array(matches.foods.dropFirst()), origin: origin))
            } else {
                found.lookupFailed = found.lookupFailed || matches.failed
                found.items.append(await estimated(mention, origin: origin))
            }
        }
        Self.logger.info("""
        Meal read; foods=\(found.items.count); estimated=\(found.items.count(where: \.isEstimate)); \
        lookup_failed=\(found.lookupFailed)
        """)
        return found
    }

    /// Searches again for foods that were only estimated.
    func retry(_ items: [MealItem]) async throws -> Found {
        let estimates = items.filter(\.isEstimate)
        guard let origin = estimates.first?.origin else { return Found(items: items) }
        var found = try await lookUp(MealMention(foods: estimates.map(\.mention)), origin: origin)
        var new = found.items[...]
        found.items = items.map { item in
            guard item.isEstimate, let retried = new.popFirst(), !retried.isEstimate else { return item }
            return retried
        }
        return found
    }

    /// Uses another listed food for the same amount, or an estimate when `match` is nil.
    func replace(_ item: MealItem, with match: FoundFood?) async -> MealItem {
        let others = [item.match].compactMap { $0 } + item.others.filter { $0.id != match?.id }
        guard let match else { return await estimated(item.mention, others: others, origin: item.origin) }
        return MealItem(item.mention, match: await detailed(match), others: others, origin: item.origin)
    }

    private func estimated(_ mention: FoodMention, others: [FoundFood] = [], origin: String) async -> MealItem {
        var per100: [Nutrient: Double] = [:]
        if let composed = await decomposedPer100(for: mention) {
            per100 = composed
        } else {
            do {
                per100 = try await estimate(mention)
            } catch {
                // The food is still listed, with amounts to fill in.
                Self.logger.error("Food estimate failed; reason=\(MealReader.reason(error), privacy: .public)")
            }
        }
        // A picture stays the origin, because everything from it is an estimate.
        let food = mention.estimated(per100: per100, origin: origin == "photo" ? origin : "estimate")
        return MealItem(mention, estimate: food, others: others, origin: origin)
    }

    private func decomposedPer100(for mention: FoodMention) async -> [Nutrient: Double]? {
        let ingredients: [IngredientEstimate]
        do {
            ingredients = try await decompose(mention)
        } catch {
            return nil
        }
        guard ingredients.count >= 2 else { return nil }
        let totalGrams = ingredients.reduce(0) { $0 + $1.grams }
        guard totalGrams > 0 else { return nil }
        var matchedGrams = 0.0
        var totals: [Nutrient: Double] = [:]
        var weightsByNutrient: [Nutrient: Double] = [:]
        for ingredient in ingredients {
            guard let food = await everydayMatch(for: ingredient.name) else { continue }
            matchedGrams += ingredient.grams
            for (nutrient, per100) in food.per100 {
                totals[nutrient, default: 0] += per100 * ingredient.grams / 100
                weightsByNutrient[nutrient, default: 0] += ingredient.grams
            }
        }
        guard matchedGrams / totalGrams >= 0.5, totals[.calories] != nil else { return nil }
        var result: [Nutrient: Double] = [:]
        for (nutrient, total) in totals {
            guard let weight = weightsByNutrient[nutrient], weight > 0 else { continue }
            result[nutrient] = (total / weight * 1000).rounded() / 10
        }
        return result
    }

    private func everydayMatch(for rawName: String) async -> FoundFood? {
        let name = String(rawName.prefix(100))
        let listed = FoodRanking.usdaName(name)
        var queries = [listed]
        if listed.lowercased() != name.lowercased() { queries.append(name) }
        let withoutPrep = FoodRanking.withoutPreparation(listed)
        if !withoutPrep.isEmpty { queries.append(withoutPrep) }
        let withoutMod = FoodRanking.withoutModifiers(listed)
        if !withoutMod.isEmpty, !queries.contains(withoutMod) { queries.append(withoutMod) }
        for query in queries where !query.isEmpty {
            guard let found = try? await search(.usda, query),
                  let best = FoodRanking(query).readyToEat(found).first
            else { continue }
            return best
        }
        return nil
    }

    private func detailed(_ food: FoundFood) async -> FoundFood {
        guard food.lacksDetails, let detailed = try? await details(food) else { return food }
        return detailed
    }

    private func matches(for mention: FoodMention) async -> Matches {
        var result = Matches()
        func look(in source: FoodCatalogue.Source, for query: String, keep: (FoodRanking, [FoundFood]) -> [FoundFood]) async {
            guard result.foods.isEmpty, !query.isEmpty else { return }
            do {
                result.foods = Array(keep(FoodRanking(query), try await search(source, query)).prefix(Self.mostOthers + 1))
            } catch {
                result.failed = true
            }
        }
        let name = String(mention.name.prefix(100))
        if mention.statedGrams() == nil, let logged = history.exactMatch(for: name).first {
            result.foods = [FoundFood(logged: logged)]
            return result
        }
        let listed = FoodRanking.usdaName(name)
        await look(in: .usda, for: listed) { $0.readyToEat($1) }
        if listed.lowercased() != name.lowercased() {
            await look(in: .usda, for: name) { $0.readyToEat($1) }
        }
        // The USDA leaves these words out of many names, and the search needs every word.
        await look(in: .usda, for: FoodRanking.withoutPreparation(listed)) { $0.readyToEat($1) }
        // A plain food must not turn into some packaged one because the USDA could not be asked.
        let needsBrand = result.failed
        await look(in: .openFoodFacts, for: name) { $0.packaged($1, needsBrand: needsBrand) }
        if result.foods.isEmpty, !result.failed {
            await look(in: .usda, for: FoodRanking.withoutModifiers(listed)) { $0.readyToEat($1) }
            if listed.lowercased() != name.lowercased() {
                await look(in: .usda, for: FoodRanking.withoutModifiers(name)) { $0.readyToEat($1) }
            }
        }
        if let best = result.foods.first { result.foods[0] = await detailed(best) }
        return result
    }
}

/// What happens from describing a meal to adding it.
@MainActor
final class MealLog: ObservableObject {
    enum Phase: Equatable {
        case waiting, reading, done
        case failed(String)
    }

    @Published private(set) var phase = Phase.waiting
    @Published var items: [MealItem] = []
    @Published private(set) var lookupFailed = false
    /// The food whose match is being changed.
    @Published private(set) var changing: MealItem.ID?
    private let finder: MealFinder
    private var work: Task<Void, Never>?
    private var change: Task<Void, Never>?

    init(finder: MealFinder) { self.finder = finder }

    deinit {
        work?.cancel()
        change?.cancel()
    }

    /// `found` is told the meal when the description names one.
    func find(_ text: String, found: @escaping (Meal) -> Void = { _ in }) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        find(.text(text), found: found)
    }

    func find(_ photo: MealPhoto) { find(.photo(photo)) { _ in } }

    private func find(_ input: MealInput, found: @escaping (Meal) -> Void) {
        guard phase != .reading else { return }
        clear()
        run(found: found) { [finder] in try await finder.find(input) }
    }

    /// Searches again without reading the meal again, so corrections to other foods stay.
    func retryLookup() {
        guard phase == .done, changing == nil else { return }
        run { [finder, items] in try await finder.retry(items) }
    }

    private func run(found: @escaping (Meal) -> Void = { _ in }, _ find: @escaping @MainActor () async throws -> MealFinder.Found) {
        phase = .reading
        work = Task { [weak self] in
            do {
                let result = try await find()
                guard !Task.isCancelled, let self else { return }
                guard !result.items.isEmpty else { return self.phase = .failed("No foods were found.") }
                self.items = result.items
                self.lookupFailed = result.lookupFailed
                self.phase = .done
                result.meal.map(found)
            } catch {
                guard !Task.isCancelled else { return }
                self?.phase = .failed(MealReader.message(for: error))
            }
        }
    }

    /// Stops unfinished work. Foods that were already found stay.
    func stop() {
        work?.cancel()
        if phase == .reading { phase = items.isEmpty ? .waiting : .done }
    }

    func clear() {
        work?.cancel()
        change?.cancel()
        changing = nil
        items = []
        lookupFailed = false
        phase = .waiting
    }

    func finish() async {
        await work?.value
        await change?.value
    }

    func replace(_ item: MealItem, with match: FoundFood?) {
        guard changing == nil else { return }
        changing = item.id
        change = Task { [weak self, finder] in
            let new = await finder.replace(item, with: match)
            guard !Task.isCancelled, let self else { return }
            if let index = self.items.firstIndex(where: { $0.id == item.id }) { self.items[index] = new }
            self.changing = nil
        }
    }

    func remove(_ item: MealItem) {
        items.removeAll { $0.id == item.id }
        if items.isEmpty { clear() }
    }

    var problem: String? {
        items.lazy.compactMap { item in item.draft.problem.map { "\(item.draft.name): \($0)" } }.first
    }

    /// Saves each food once, even when a later one fails and this runs again. Returns what went wrong.
    func add(meal: Meal, save: (FoodDraft, String) -> String?) -> String? {
        while let item = items.first {
            guard let food = item.draft.value(meal: meal) else { return problem }
            if let failure = save(food, item.draft.food.origin) { return failure }
            items.removeFirst()
        }
        return nil
    }
}
