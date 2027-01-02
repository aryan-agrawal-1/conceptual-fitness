import Foundation

/// One list of foods from both sources, a few at a time. Rows that are already on screen never move.
@MainActor
final class FoodResults: ObservableObject {
    typealias Source = FoodCatalogue.Source

    private struct Progress {
        var foods: [FoundFood] = []
        var nextPage = 1
        var hasMore = true
    }

    static let step = 10

    /// Everything loaded so far, of which `visible` is on screen.
    @Published private(set) var foods: [FoundFood] = []
    @Published private(set) var loading: Set<Source> = []
    @Published private(set) var failures: [Source: any Error] = [:]
    @Published private var limit = step
    private let load: @MainActor (Source, String, Int) async throws -> FoundFoods
    /// How long the first source to answer waits for the other, so that the best of both comes first.
    private let patience: Duration
    private var query = ""
    private var progress: [Source: Progress] = [:]
    private var workers: [Source: Task<Void, Never>] = [:]
    private var waiting: Task<Void, Never>?

    init(patience: Duration = .seconds(1.5), load: @escaping @MainActor (Source, String, Int) async throws -> FoundFoods) {
        self.patience = patience
        self.load = load
    }

    deinit {
        workers.values.forEach { $0.cancel() }
        waiting?.cancel()
    }

    var visible: ArraySlice<FoundFood> { foods.prefix(limit) }
    var hasMore: Bool { foods.count > limit || !unfinished.isEmpty }

    private var unfinished: [Source] {
        Source.allCases.filter { failures[$0] == nil && progress[$0]?.hasMore == true }
    }

    func search(for query: String) {
        clear()
        self.query = query
        for source in Source.allCases { loadNext(source) }
    }

    func clear() {
        workers.values.forEach { $0.cancel() }
        waiting?.cancel()
        waiting = nil
        workers = [:]
        progress = [:]
        foods = []
        loading = []
        failures = [:]
        limit = Self.step
    }

    func showMore() {
        limit = visible.count + Self.step
        guard foods.count < limit else { return }
        for source in unfinished { loadNext(source) }
    }

    func retry() {
        if !foods.isEmpty {
            foods = Array(visible)
            limit = foods.count + Self.step
        }
        for source in failures.keys { loadNext(source) }
    }

    func finishLoading() async {
        for worker in workers.values { await worker.value }
    }

    private func loadNext(_ source: Source) {
        guard !loading.contains(source) else { return }
        loading.insert(source)
        failures[source] = nil
        let page = progress[source, default: Progress()].nextPage
        workers[source] = Task { [weak self, load, query] in
            do {
                let found = try await load(source, query, page)
                guard !Task.isCancelled else { return }
                self?.add(found, from: source)
            } catch {
                guard !Task.isCancelled else { return }
                self?.failures[source] = error
            }
            self?.finish(source)
        }
    }

    private func add(_ page: FoundFoods, from source: Source) {
        progress[source, default: Progress()].foods += page.foods
        progress[source]?.hasMore = page.hasMore
        progress[source]?.nextPage += 1
    }

    private func finish(_ source: Source) {
        loading.remove(source)
        waiting?.cancel()
        guard !loading.isEmpty, foods.isEmpty else { return arrange() }
        waiting = Task { [weak self, patience] in
            do { try await Task.sleep(for: patience) } catch { return }
            self?.arrange()
        }
    }

    private func arrange() {
        let kept = Array(visible)
        var known = Set(kept.map(\.id))
        var listings = Set(kept.map(\.listing))
        let ranked = FoodRanking(query).merge(everyday: progress[.usda]?.foods ?? [], packaged: progress[.openFoodFacts]?.foods ?? [])
        foods = kept + ranked.filter { known.insert($0.id).inserted && listings.insert($0.listing).inserted }
    }
}

private extension FoundFood {
    /// What a row shows. Open Food Facts often has the same product under several barcodes.
    var listing: String {
        switch id {
        case .usda(let id): "usda \(id)"
        case .cofid(let code): "cofid \(code)"
        case .label(let id): "label \(id)"
        case .estimate(let id): "estimate \(id)"
        case .logged: loggedName
        case .openFoodFacts: "\(loggedName.lowercased()) \(per100[.calories].map { "\($0.rounded())" } ?? "")"
        }
    }
}

/// Orders found foods by how plainly they match what was typed.
struct FoodRanking {
    /// Lower is better: exactly the food, then kinds of it, then foods that only contain it.
    private enum Match: Int {
        case exact, head, kind, contains, loose
    }

    /// Words that USDA adds to the plainest version of a food.
    private static let plainWords: Set<String> = ["raw", "nfs"]
    private static let descriptorWords: Set<String> = [
        "raw", "nfs", "ns", "as", "to", "cooked", "baked", "boiled", "roasted", "steamed", "grilled", "brewed",
        "plain", "whole", "regular", "fresh", "or", "and", "in", "from", "restaurant", "retail", "homemade",
        "canned", "not", "specified", "method", "cooking", "fat", "added", "salted", "unsalted", "white"
    ]
    private static let derivedWords: Set<String> = [
        "milk", "cake", "salad", "soup", "sauce", "powder", "flour", "oil", "topping", "mix",
        "substitute", "drink", "juice", "bar", "cracker", "cookie", "pie", "pudding", "split", "paste",
        "broth", "stock", "flavor", "seasoning", "gravy", "dressing", "dip", "leaves", "seed", "dessert",
        "candy", "jam", "jelly", "syrup", "lunchmeat", "loaf", "spread", "bread"
    ]
    private let query: Set<String>

    init(_ query: String) {
        self.query = Set(Self.words(query))
    }

    func everyday(_ foods: [FoundFood]) -> [FoundFood] {
        sorted(foods) { food in
            match(food).rawValue * 1000 + derivedPenalty(food) + everydayPlainness(food)
        }
    }

    private func everydayPlainness(_ food: FoundFood) -> Int {
        let name = food.name.lowercased()
        if name.contains(/\bnfs\b|\bns as to\b/) { return -10 }
        return extraWords(food)
    }

    /// Takes turns between the sources, starting with the better match, or the everyday food when they are equal.
    func merge(everyday: [FoundFood], packaged: [FoundFood]) -> [FoundFood] {
        let everyday = self.everyday(everyday)
        let packaged = sorted(packaged) { match($0).rawValue }
        var turns = [everyday, packaged]
        if let first = everyday.first, let other = packaged.first, match(other).rawValue < match(first).rawValue { turns.reverse() }
        return (0..<max(everyday.count, packaged.count)).flatMap { index in
            turns.compactMap { $0.indices.contains(index) ? $0[index] : nil }
        }
    }

    /// Foods that match equally well stay in the order their source gave them.
    private func sorted(_ foods: [FoundFood], by score: (FoundFood) -> Int) -> [FoundFood] {
        foods.map { (food: $0, score: score($0)) }.enumerated()
            .sorted { ($0.element.score, $0.offset) < ($1.element.score, $1.offset) }
            .map { $0.element.food }
    }

    private func match(_ food: FoundFood) -> Match {
        let name = Self.words(food.name)
        guard query.isSubset(of: name) else {
            return query.isSubset(of: name + Self.words(food.brand ?? "")) ? .contains : .loose
        }
        if Set(name).subtracting(query).isSubset(of: Self.plainWords) { return .exact }
        let head = Set(Self.words(String(food.name.split(separator: ",", maxSplits: 1).first ?? "")))
        if !head.isEmpty, head.isSubset(of: query) { return .head }
        return name.first.map(query.contains) == true ? .kind : .contains
    }

    private func derivedPenalty(_ food: FoundFood) -> Int {
        let extra = Set(Self.words(food.name)).subtracting(query)
        return extra.isDisjoint(with: Self.derivedWords) ? 0 : 500
    }

    /// Raw foods count as two words shorter, so "Chicken, breast, skinless, raw" comes before "Chicken breast, rotisserie".
    private func extraWords(_ food: FoundFood) -> Int {
        let extra = Set(Self.words(food.name)).subtracting(query)
        return extra.subtracting(Self.plainWords).count - (extra.contains("raw") ? 2 : 0)
    }

    /// Foods that have every word, with meat that is raw and grains that are dry after what is ready to eat.
    func readyToEat(_ foods: [FoundFood]) -> [FoundFood] {
        sorted(fitting(foods)) { food in
            (isUncooked(food) ? 100_000 : 0) + match(food).rawValue * 1000 + derivedPenalty(food) + plainness(food)
        }
    }

    private func fitting(_ foods: [FoundFood]) -> [FoundFood] { foods.filter { match($0) != .loose } }

    /// Foods that only contain what was asked for are left out, unless their brand was named.
    func packaged(_ foods: [FoundFood], needsBrand: Bool = false) -> [FoundFood] {
        var listings: Set<String> = []
        return sorted(fitting(foods).filter { food in
            if needsBrand { return namesBrand(of: food) }
            return !query.isDisjoint(with: Self.words(food.brand ?? "")) || match(food).rawValue <= Match.kind.rawValue
        }) { match($0).rawValue }.filter { listings.insert($0.listing).inserted }
    }

    private func namesBrand(of food: FoundFood) -> Bool {
        let brands = (food.brand ?? "").split(separator: ",").map { Set(Self.words(String($0))) }.filter { !$0.isEmpty }
        return brands.contains { $0.isSubset(of: query) || !$0.subtracting(Self.words(food.name)).isDisjoint(with: query) }
    }

    /// Lower is plainer. The USDA marks its typical version of a food, and says "with" when something is added.
    private func plainness(_ food: FoundFood) -> Int {
        let name = food.name.lowercased()
        let portionBonus = food.portions.isEmpty ? 4 : 0
        if name.contains(/\bnfs\b|\bns as to\b/) { return portionBonus }
        let extra = Set(Self.words(food.name)).subtracting(query)
        let heavy = extra.subtracting(Self.descriptorWords).count * 10
        let withPenalty = name.contains(/\bwith\b/) && !query.contains("with") ? 20 : 0
        return max(1, heavy + extra.count + withPenalty + portionBonus)
    }

    /// Raw fruit and vegetables have little protein, and are eaten that way.
    private func isUncooked(_ food: FoundFood) -> Bool {
        let name = food.name.lowercased().replacing("dry roasted", with: "")
        let words = Set(Self.words(name)).intersection(Self.uncookedWords)
        return !words.isEmpty && words.isDisjoint(with: query) && (food.per100[.protein] ?? 0) >= 5
    }

    private static let uncookedWords: Set<String> = ["raw", "dry", "uncooked", "unprepared"]
    static let preparationWords: Set<String> = ["cooked", "fresh", "homemade", "plain", "hot", "cold", "a", "of", "with", "and", "the"]
    private static let modifierWords: Set<String> = preparationWords.union([
        "toasted", "grilled", "baked", "fried", "roasted", "steamed", "poached", "boiled", "smoked",
        "sliced", "diced", "chopped", "grated", "shredded", "melted", "mashed", "organic", "local",
        "creamy", "spicy", "crispy", "crunchy", "warm", "iced", "chilled", "large", "medium", "small",
        "extra", "lean", "ripe", "sweet", "salted", "unsalted", "light", "skinless", "boneless",
        "marinated", "seasoned", "buttered", "canned", "tinned", "frozen", "dried", "instant"
    ])

    /// What the USDA calls foods that have another name in Britain.
    private static let usdaNames: [(name: String, usda: String)] = [
        ("toast", "bread toasted"), ("crisps", "potato chips"), ("porridge", "oatmeal"), ("lager", "beer"),
        ("jacket potato", "baked potato"), ("flat white", "coffee latte"), ("latte", "coffee latte"),
        ("black coffee", "coffee brewed"), ("americano", "coffee brewed"), ("espresso", "coffee espresso"),
        ("cappuccino", "coffee cappuccino"), ("black tea", "tea brewed"), ("green tea", "tea green"),
        ("spag bol", "spaghetti bolognese"), ("fish fingers", "fish sticks"),
        ("prawns", "shrimp"), ("prawn", "shrimp"), ("aubergine", "eggplant"), ("courgette", "zucchini"),
        ("beetroot", "beets"), ("rocket", "arugula"), ("sweetcorn", "corn"), ("yoghurt", "yogurt"),
        ("wholemeal", "whole wheat"), ("mince", "ground beef"), ("whole milk", "milk whole"),
        ("full fat milk", "milk whole"), ("semi skimmed milk", "milk reduced fat"), ("skimmed milk", "milk skim"),
        ("fizzy drink", "soft drink")
    ]

    static func usdaName(_ name: String, isUK: Bool = Locale.current.region?.identifier == "GB") -> String {
        let words = words(name)
        for (british, usda) in usdaNames + (isUK ? [("chips", "french fries"), ("biscuits", "cookies")] : []) {
            let british = Self.words(british)
            // Only as the food itself, so that "toasted sandwich" and "French toast" stay as they are.
            guard words.suffix(british.count) == british[...], !words.contains("french"), !words.contains("potato") else { continue }
            return (words.dropLast(british.count) + [usda]).joined(separator: " ")
        }
        return name
    }

    /// Empty when nothing would change, so that the same search does not run twice.
    static func withoutPreparation(_ name: String) -> String {
        let all = name.split(whereSeparator: \.isWhitespace)
        let kept = all.filter { !preparationWords.contains($0.lowercased()) }
        return kept.count == all.count ? "" : kept.joined(separator: " ")
    }

    static func withoutModifiers(_ name: String) -> String {
        let all = name.split(whereSeparator: \.isWhitespace)
        let kept = all.filter { !modifierWords.contains($0.lowercased()) }
        guard kept.count < all.count, !kept.isEmpty else { return "" }
        return kept.joined(separator: " ")
    }

    /// Plain words without accents, in the singular as far as spelling allows.
    static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacing(/['’]/, with: "")
            .split { !$0.isLetter && !$0.isNumber }
            .map { word in
                if word.count > 4, word.hasSuffix("ies") { return String(word.dropLast(3)) + "y" }
                if word.count > 4, word.hasSuffix("oes") { return String(word.dropLast(2)) }
                return String(word.count > 3 && word.hasSuffix("s") && !word.hasSuffix("ss") ? word.dropLast() : word)
            }
    }
}
