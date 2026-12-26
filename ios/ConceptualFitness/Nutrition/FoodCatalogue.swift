import Foundation
import OSLog

/// A food someone else has measured, with amounts per 100 g, or per 100 ml for some drinks.
struct FoundFood: Hashable, Identifiable {
    struct Portion: Hashable {
        let name: String
        let grams: Double
    }

    enum ID: Hashable {
        case usda(Int)
        case openFoodFacts(barcode: String)
    }

    let id: ID
    var name: String
    var brand: String?
    /// A nutrient that is missing here is unknown, never zero.
    var per100: [Nutrient: Double]
    var portions: [Portion] = []
    var unit = "g"

    /// Brands are kept in the name so that two makes of the same thing stay apart in the food history.
    var loggedName: String {
        guard let brand, !name.localizedCaseInsensitiveContains(brand) else { return String(name.prefix(200)) }
        return String("\(name), \(brand)".prefix(200))
    }

    func value(grams: Double, meal: Meal? = nil, at time: Date = Date()) -> FoodValue {
        let stamp = JournalCoding.timestamp(time)
        var value = FoodValue(entryDate: String(stamp.prefix(10)), loggedAt: stamp, name: loggedName, meal: meal)
        for (nutrient, amount) in per100 {
            value[keyPath: nutrient.amount] = (amount * grams / 10).rounded() / 10
        }
        return value
    }
}

struct FoundFoods {
    let foods: [FoundFood]
    let hasMore: Bool
}

/// Finds plain foods through the account's server, which holds the USDA key, and packaged ones in Open Food Facts.
@MainActor
struct FoodCatalogue {
    enum Source: String {
        case usda
        case openFoodFacts = "open_food_facts"
    }

    private static let logger = Logger(subsystem: "ConceptualFitness", category: "FoodSearch")
    private let connection: InsightsConnection
    private let loadPublic: @MainActor (URLRequest) async throws -> Data

    init(connection: InsightsConnection, loadPublic: (@MainActor (URLRequest) async throws -> Data)? = nil) {
        self.connection = connection
        self.loadPublic = loadPublic ?? OpenFoodFacts.load
    }

    func search(_ source: Source, for query: String, page: Int) async throws -> FoundFoods {
        try await logged("search", source) {
            switch source {
            case .usda:
                let request = try connection.post("nutrition/foods/search", body: USDAFoods.Search(query: query, page: page))
                return try USDAFoods.page(from: try await connection.perform(request))
            case .openFoodFacts:
                guard let request = OpenFoodFacts.search(for: query, page: page) else {
                    return FoundFoods(foods: [], hasMore: false)
                }
                return try OpenFoodFacts.page(from: try await loadPublic(request))
            }
        }
    }

    /// The same food with the portions people eat it in, which searches leave out.
    func details(of food: FoundFood) async throws -> FoundFood {
        switch food.id {
        case .usda(let id):
            try await logged("lookup", .usda) {
                let request = URLRequest(url: connection.url("nutrition/foods/\(id)"))
                return try USDAFoods.food(from: try await connection.perform(request))
            }
        case .openFoodFacts(let barcode):
            try await logged("lookup", .openFoodFacts) {
                try OpenFoodFacts.product(from: try await loadPublic(OpenFoodFacts.product(barcode)))
            }
        }
    }

    /// Never logs what was searched for or opened.
    private func logged<Value>(_ step: String, _ source: Source, _ work: () async throws -> Value) async throws -> Value {
        do {
            return try await work()
        } catch let error where InsightsConnection.isCancellation(error) {
            throw error
        } catch {
            let reason = error is DecodingError ? "unexpected_reply" : "request_failure"
            Self.logger.error("""
            Food \(step, privacy: .public) failed; source=\(source.rawValue, privacy: .public); \
            status=\(InsightsConnection.status(error)); reason=\(reason, privacy: .public)
            """)
            throw error
        }
    }
}

enum USDAFoods {
    struct Search: Encodable {
        let query: String
        let page: Int
    }

    private struct Page: Decodable {
        let foods: [Food]
        let hasMore: Bool

        enum CodingKeys: String, CodingKey {
            case foods
            case hasMore = "has_more"
        }
    }

    private struct Food: Decodable {
        struct Portion: Decodable {
            let name: String
            let grams: Double
        }

        let id: Int
        let name: String
        let per100g: [String: Double?]
        let portions: [Portion]?

        enum CodingKeys: String, CodingKey {
            case id, name, portions
            case per100g = "per_100g"
        }

        var found: FoundFood {
            FoundFood(
                id: .usda(id), name: name,
                per100: Nutrient.allCases.reduce(into: [:]) { $0[$1] = per100g[$1.serverKey] ?? nil },
                portions: (portions ?? []).map { FoundFood.Portion(name: $0.name, grams: $0.grams) }
            )
        }
    }

    static func page(from data: Data) throws -> FoundFoods {
        let page = try JSONDecoder().decode(Page.self, from: data)
        return FoundFoods(foods: page.foods.map(\.found), hasMore: page.hasMore)
    }

    static func food(from data: Data) throws -> FoundFood {
        try JSONDecoder().decode(Food.self, from: data).found
    }
}

private extension Nutrient {
    var serverKey: String {
        switch self {
        case .calories: "calories_kcal"
        case .protein: "protein_g"
        case .carbs: "carbs_g"
        case .fat: "fat_g"
        case .fiber: "fiber_g"
        case .sugar: "sugar_g"
        case .sodium: "sodium_mg"
        }
    }
}

/// The search that is open on screen, one source at a time so that either can fail alone.
@MainActor
final class FoodResults: ObservableObject {
    enum Status: Equatable {
        case idle, loading, loaded
        case failed(String)
    }

    @Published private(set) var foods: [FoundFood] = []
    @Published private(set) var status = Status.idle
    private(set) var hasMore = false
    private let load: @MainActor (String, Int) async throws -> FoundFoods
    private var query = ""
    private var nextPage = 1
    private var worker: Task<Void, Never>?

    init(load: @escaping @MainActor (String, Int) async throws -> FoundFoods) {
        self.load = load
    }

    deinit { worker?.cancel() }

    func search(for query: String) {
        clear()
        self.query = query
        loadNext()
    }

    func clear() {
        worker?.cancel()
        foods = []
        hasMore = false
        nextPage = 1
        status = .idle
    }

    /// Loads the next page, or tries again the one that failed.
    func loadNext() {
        worker?.cancel()
        status = .loading
        worker = Task { [weak self, load, query, nextPage] in
            do {
                let page = try await load(query, nextPage)
                guard !Task.isCancelled else { return }
                self?.add(page)
            } catch {
                guard !Task.isCancelled else { return }
                self?.status = .failed(Self.message(for: error))
            }
        }
    }

    func finishLoading() async { await worker?.value }

    private func add(_ page: FoundFoods) {
        var known = Set(foods.map(\.id))
        foods += page.foods.filter { known.insert($0.id).inserted }
        hasMore = page.hasMore
        nextPage += 1
        status = .loaded
    }

    static func message(for error: Error) -> String {
        if (error as? URLError)?.code == .notConnectedToInternet { return "You’re offline. Connect to search for foods." }
        return InsightsConnection.status(error) == 429
            ? "That’s a lot of searches. Wait a minute, then try again."
            : "This search isn’t working right now. Try again, or add the food yourself."
    }
}
