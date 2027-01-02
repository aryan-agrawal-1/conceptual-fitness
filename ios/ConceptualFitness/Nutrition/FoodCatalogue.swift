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
        case cofid(String)
        case openFoodFacts(barcode: String)
        case label(UUID)
        /// Amounts the model on this device guessed.
        case estimate(UUID)
        /// Something logged before, whose weight is not known.
        case logged
    }

    let id: ID
    var name: String
    var brand: String?
    /// A nutrient that is missing here is unknown, never zero.
    var per100: [Nutrient: Double]
    var portions: [Portion] = []
    var unit = "g"
    /// How it was found, as the server names it.
    var origin = "manual"
    var hasDetails = false
    /// False when the amounts are for the whole portion and its weight is unknown.
    var isWeighed: Bool { id != .logged }

    /// Brands are kept in the name so that two makes of the same thing stay apart in the food history.
    var loggedName: String {
        guard let brand, !name.isEmpty, !name.localizedCaseInsensitiveContains(brand) else { return String(name.prefix(200)) }
        return String("\(name), \(brand)".prefix(200))
    }

    /// Searches leave out the portions. Foods that were scanned or logged arrive with everything that is known.
    var lacksDetails: Bool {
        switch id {
        case .usda: !hasDetails
        case .openFoodFacts: origin == "manual"
        case .cofid, .label, .estimate, .logged: false
        }
    }

    func value(grams: Double, meal: Meal? = nil, at time: Date = Date()) -> FoodValue {
        let stamp = JournalCoding.timestamp(time)
        var value = FoodValue(entryDate: String(stamp.prefix(10)), loggedAt: stamp, origin: origin, name: loggedName, meal: meal)
        for (nutrient, amount) in per100 {
            // One portion of something logged before keeps exactly the amounts it was logged with.
            value[keyPath: nutrient.amount] = !isWeighed && grams == 100 ? amount : (amount * grams / 10).rounded() / 10
        }
        return value
    }
}

extension FoundFood {
    init(logged value: FoodValue) {
        self.init(
            id: .logged, name: value.name ?? "",
            per100: Nutrient.allCases.reduce(into: [:]) { $0[$1] = value[keyPath: $1.amount] },
            portions: [Portion(name: "portion", grams: 100)], origin: value.origin
        )
    }
}

struct FoundFoods {
    let foods: [FoundFood]
    let hasMore: Bool
}

/// Finds plain foods through the account's server, which holds the USDA key, and packaged ones in Open Food Facts.
@MainActor
struct FoodCatalogue {
    enum Source: String, CaseIterable {
        case usda
        case openFoodFacts = "open_food_facts"
    }

    private static let logger = Logger(subsystem: "ConceptualFitness", category: "FoodSearch")
    private let connection: InsightsConnection
    private let local: LocalFoodDatabase?
    private let loadPublic: @MainActor (URLRequest) async throws -> Data

    init(connection: InsightsConnection, local: LocalFoodDatabase? = .bundled, loadPublic: (@MainActor (URLRequest) async throws -> Data)? = nil) {
        self.connection = connection
        self.local = local
        self.loadPublic = loadPublic ?? OpenFoodFacts.load
    }

    func search(_ source: Source, for query: String, page: Int) async throws -> FoundFoods {
        try await logged("search", source) {
            switch source {
            case .usda:
                if let local, local.isAvailable {
                    return local.search(for: query, page: page)
                }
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
            guard food.lacksDetails else { return food }
            return try await logged("lookup", .usda) {
                let request = URLRequest(url: connection.url("nutrition/foods/\(id)"))
                return try USDAFoods.food(from: try await connection.perform(request))
            }
        case .openFoodFacts(let barcode):
            return try await logged("lookup", .openFoodFacts) {
                try OpenFoodFacts.product(from: try await loadPublic(OpenFoodFacts.product(barcode)))
            }
        case .cofid, .label, .estimate, .logged: return food
        }
    }

    /// The product with a scanned barcode, or nil when it is not listed. It can be listed without any amounts.
    func product(barcode: String) async throws -> FoundFood? {
        try await logged("barcode", .openFoodFacts) {
            do {
                var food = try OpenFoodFacts.listing(from: try await loadPublic(OpenFoodFacts.product(barcode)))
                food?.origin = "barcode"
                return food
            } catch where InsightsConnection.status(error) == 404 {
                return nil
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

        /// Leaves out "not further specified" and the name of a labelling law.
        private static func plain(_ portion: String) -> String {
            portion.replacing(", NFS", with: "").replacing("NLEA serving", with: "serving")
        }

        var found: FoundFood {
            let per100 = Nutrient.allCases.reduce(into: [Nutrient: Double]()) { $0[$1] = per100g[$1.serverKey] ?? nil }
            let portions = (portions ?? []).map { FoundFood.Portion(name: Self.plain($0.name), grams: $0.grams) }
            return FoundFood(
                id: .usda(id), name: name, per100: per100,
                portions: PortionOrder(food: name, calories: per100[.calories]).sorted(portions),
                hasDetails: portions != nil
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
