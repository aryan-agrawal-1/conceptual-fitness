import Foundation
import OSLog
import SQLite3

@MainActor
final class LocalFoodDatabase {
    static let bundled = LocalFoodDatabase(
        url: Bundle.main.url(forResource: "foods", withExtension: "sqlite")
            ?? Bundle(for: LocalFoodDatabase.self).url(forResource: "foods", withExtension: "sqlite")
    )

    private static let pageSize = 25
    private static let candidateLimit = 200
    private static let logger = Logger(subsystem: "ConceptualFitness", category: "FoodSearch")
    private let url: URL?
    private var handle: OpaquePointer?
    private var didAttemptOpen = false

    init(url: URL?) {
        self.url = url
    }

    deinit {
        if let handle { sqlite3_close(handle) }
    }

    var isAvailable: Bool { open() != nil }

    func search(for query: String, page: Int) -> FoundFoods {
        let candidates = fetchCandidates(for: query, limit: Self.candidateLimit)
        guard !candidates.isEmpty else { return FoundFoods(foods: [], hasMore: false) }
        let ranked = FoodRanking(query).everyday(candidates)
        let start = max(0, (page - 1) * Self.pageSize)
        guard start < ranked.count else { return FoundFoods(foods: [], hasMore: false) }
        let end = min(ranked.count, start + Self.pageSize)
        return FoundFoods(foods: Array(ranked[start..<end]), hasMore: end < ranked.count)
    }

    private func fetchCandidates(for query: String, limit: Int) -> [FoundFood] {
        guard let db = open() else { return [] }
        let tokens = FoodRanking.words(query)
        guard !tokens.isEmpty else { return [] }
        let ftsQuery = tokens.map { "\"\($0)\"" }.joined(separator: " ")
        let sql = """
        SELECT f.source, f.external_id, f.name, f.calories, f.protein, f.carbs, f.fat, f.fiber, f.sugar, f.sodium, f.portions
        FROM foods_fts
        JOIN foods f ON f.id = foods_fts.rowid
        WHERE foods_fts MATCH ?
        ORDER BY CASE WHEN f.name LIKE '%NFS%' OR f.name LIKE '%NS as to%' THEN 0 ELSE 1 END, bm25(foods_fts), f.source
        LIMIT ?
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return [] }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, ftsQuery, -1, transient)
        sqlite3_bind_int(statement, 2, Int32(limit))
        var foods: [FoundFood] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let food = decodeRow(statement) { foods.append(food) }
        }
        return foods
    }

    private func open() -> OpaquePointer? {
        if let handle { return handle }
        guard !didAttemptOpen else { return nil }
        didAttemptOpen = true
        guard let url else { return nil }
        var db: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
        guard status == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            Self.logger.error("Local food database failed to open; status=\(status)")
            return nil
        }
        handle = db
        return db
    }

    private func decodeRow(_ statement: OpaquePointer) -> FoundFood? {
        let source = Int(sqlite3_column_int(statement, 0))
        guard let externalID = columnText(statement, 1),
              let name = columnText(statement, 2),
              !name.isEmpty
        else { return nil }
        let id: FoundFood.ID = switch source {
        case 4: .cofid(externalID)
        default: .usda(Int(externalID) ?? 0)
        }
        var per100: [Nutrient: Double] = [:]
        per100[.calories] = columnDouble(statement, 3)
        per100[.protein] = columnDouble(statement, 4)
        per100[.carbs] = columnDouble(statement, 5)
        per100[.fat] = columnDouble(statement, 6)
        per100[.fiber] = columnDouble(statement, 7)
        per100[.sugar] = columnDouble(statement, 8)
        per100[.sodium] = columnDouble(statement, 9)
        let rawPortions = columnText(statement, 10) ?? ""
        let portions = parsePortions(rawPortions, foodName: name, calories: per100[.calories])
        return FoundFood(id: id, name: name, per100: per100, portions: portions, hasDetails: true)
    }

    private func parsePortions(_ raw: String, foodName: String, calories: Double?) -> [FoundFood.Portion] {
        guard !raw.isEmpty else { return [] }
        let parsed = raw.split(separator: "\n").compactMap { line -> FoundFood.Portion? in
            let parts = line.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2, let grams = Double(parts[1]), grams > 0 else { return nil }
            return FoundFood.Portion(name: String(parts[0]), grams: grams)
        }
        return PortionOrder(food: foodName, calories: calories).sorted(parsed)
    }

    private func columnText(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard let pointer = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: pointer)
    }

    private func columnDouble(_ statement: OpaquePointer, _ index: Int32) -> Double? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(statement, index)
    }
}
