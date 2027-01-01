import Foundation

/// Packaged foods from Open Food Facts, asked for straight from this device because its limits are per person.
///
/// It allows 10 searches and 15 product lookups a minute, so searches run only when asked for.
enum OpenFoodFacts {
    static let website = URL(string: "https://world.openfoodfacts.org")!
    static let license = URL(string: "https://opendatacommons.org/licenses/odbl/1-0/")!
    private static let pageSize = 25
    private static let fields = ["code", "product_name", "brands", "nutriments"]
    private static let productFields = ["product_name_en", "serving_quantity", "serving_quantity_unit"]

    /// Keeps no cookies and no copies of what was looked up.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        configuration.httpAdditionalHeaders = ["User-Agent": "ConceptualFitness/\(version)"]
        return URLSession(configuration: configuration)
    }()

    @MainActor static func load(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw HTTPResponseError(statusCode: status, code: nil) }
        return data
    }

    static func productPage(_ barcode: String) -> URL { website.appending(path: "product/\(barcode)") }

    /// Nil when there is nothing to search for.
    static func search(for query: String, page: Int, language: String? = Locale.current.language.languageCode?.identifier) -> URLRequest? {
        // Punctuation and capitals such as OR are search operators there.
        // An apostrophe is dropped instead, because "jerry s" finds almost nothing.
        let words = query.lowercased().replacing(/['’]/, with: "").split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        guard !words.isEmpty else { return nil }
        let languages = [language, "en"].compactMap { $0 }
        let url = URL(string: "https://search.openfoodfacts.org/search")!.appending(queryItems: [
            URLQueryItem(name: "q", value: words),
            URLQueryItem(name: "langs", value: (languages.first == "en" ? ["en"] : languages).joined(separator: ",")),
            URLQueryItem(name: "fields", value: fields.joined(separator: ",")),
            URLQueryItem(name: "page_size", value: "\(pageSize)"),
            URLQueryItem(name: "page", value: "\(page)")
        ])
        return URLRequest(url: url)
    }

    static func product(_ barcode: String) -> URLRequest {
        URLRequest(url: website.appending(path: "api/v2/product/\(barcode)").appending(queryItems: [
            URLQueryItem(name: "fields", value: (fields + productFields).joined(separator: ","))
        ]))
    }

    static func page(from data: Data) throws -> FoundFoods {
        let reply = try JSONDecoder().decode(SearchReply.self, from: data)
        // Many products there have no amounts yet, so logging them would add nothing.
        return FoundFoods(foods: reply.hits.compactMap(\.found).filter { !$0.per100.isEmpty }, hasMore: reply.page < reply.pageCount)
    }

    static func product(from data: Data) throws -> FoundFood {
        guard let food = try listing(from: data) else {
            throw DecodingError.valueNotFound(String.self, .init(codingPath: [], debugDescription: "The product has no name"))
        }
        return food
    }

    /// Nil when the product is not listed or has no name.
    static func listing(from data: Data) throws -> FoundFood? {
        try JSONDecoder().decode(ProductReply.self, from: data).product?.found
    }

    private struct SearchReply: Decodable {
        let hits: [Product]
        let page: Int
        let pageCount: Int

        enum CodingKeys: String, CodingKey {
            case hits, page
            case pageCount = "page_count"
        }
    }

    private struct ProductReply: Decodable {
        let product: Product?
    }

    private struct Product: Decodable {
        let code: String
        let name: String?
        /// The main name is in whatever language the product was first added in.
        let englishName: String?
        let brands: Brands?
        let nutriments: [String: Loose]?
        let servingQuantity: Loose?
        let servingUnit: String?

        enum CodingKeys: String, CodingKey {
            case code, brands, nutriments
            case name = "product_name"
            case englishName = "product_name_en"
            case servingQuantity = "serving_quantity"
            case servingUnit = "serving_quantity_unit"
        }

        /// Nil without a name, because nobody could tell what it is.
        var found: FoundFood? {
            let names = [englishName, name].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard let name = names.first(where: { !$0.isEmpty }) else { return nil }
            let serving = servingQuantity?.number ?? 0
            return FoundFood(
                id: .openFoodFacts(barcode: code), name: name, brand: brands?.first, per100: per100,
                portions: serving > 0 ? [FoundFood.Portion(name: "1 serving", grams: serving)] : [],
                unit: servingUnit == "ml" ? "ml" : "g"
            )
        }

        /// Anyone can edit these, so amounts that cannot fit in 100 g count as unknown.
        private var per100: [Nutrient: Double] {
            func amount(_ key: String, most: Double) -> Double? {
                nutriments?["\(key)_100g"]?.number.flatMap { (0...most).contains($0) ? $0 : nil }
            }
            var amounts: [Nutrient: Double] = [:]
            amounts[.calories] = amount("energy-kcal", most: 900) ?? amount("energy-kj", most: 3766).map { $0 / 4.184 }
            amounts[.protein] = amount("proteins", most: 100)
            amounts[.carbs] = amount("carbohydrates", most: 100)
            amounts[.fat] = amount("fat", most: 100)
            amounts[.fiber] = amount("fiber", most: 100)
            amounts[.sugar] = amount("sugars", most: 100)
            amounts[.sodium] = amount("sodium", most: 40).map { $0 * 1000 }
            return amounts
        }
    }

    /// Searches list brands as tags such as "xx:oatly", while a single product joins their names with commas.
    private struct Brands: Decodable {
        let first: String?

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let all = (try? container.decode([String].self)) ?? (try? container.decode(String.self))?.components(separatedBy: ",")
            first = all?.lazy.map(Self.name).first { !$0.isEmpty }
        }

        private static func name(_ brand: String) -> String {
            let name = brand.trimmingCharacters(in: .whitespacesAndNewlines).replacing(/^[a-z]{2}:/, with: "")
            guard name == name.lowercased() else { return name }
            // Tags spell "Ben & Jerry's" as "ben-jerry-s".
            return name.replacing(/-s$/, with: "'s").replacing("-", with: " ").capitalized
        }
    }

    /// Numbers there are sometimes text, and units and notes sit among them.
    private struct Loose: Decodable {
        let number: Double?

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            number = (try? container.decode(Double.self)) ?? (try? container.decode(String.self)).flatMap(Double.init)
        }
    }
}
