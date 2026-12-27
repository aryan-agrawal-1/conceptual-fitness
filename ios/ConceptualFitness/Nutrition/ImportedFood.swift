import Foundation

protocol NutrientAmounts {
    var caloriesKcal: Double? { get set }
    var proteinG: Double? { get set }
    var carbsG: Double? { get set }
    var fatG: Double? { get set }
    var fiberG: Double? { get set }
    var sugarG: Double? { get set }
    var sodiumMg: Double? { get set }
}

extension FoodValue: NutrientAmounts {}

/// What a person changed on an imported log. Anything missing keeps following the import.
struct FoodCorrection: Codable, Equatable, NutrientAmounts {
    /// False leaves the log out of totals, and true confirms that it is not a duplicate.
    var counts: Bool?
    var entryDate: String?
    var loggedAt: String?
    var name: String?
    var meal: Meal?
    var caloriesKcal: Double?
    var proteinG: Double?
    var carbsG: Double?
    var fatG: Double?
    var fiberG: Double?
    var sugarG: Double?
    var sodiumMg: Double?

    var changesValues: Bool { self != FoodCorrection(counts: counts) }
}

struct LogCorrection: Codable, Equatable, JournalEdit {
    var editedAt: String
    var mutationId: String
    /// Nil after everything was undone.
    var value: FoodCorrection?
}

extension FoodValue {
    func applying(_ correction: FoodCorrection) -> FoodValue {
        var value = self
        value.entryDate = correction.entryDate ?? entryDate
        value.loggedAt = correction.loggedAt ?? loggedAt
        value.name = correction.name ?? name
        value.meal = correction.meal ?? meal
        for nutrient in Nutrient.allCases {
            value[keyPath: nutrient.amount] = correction[keyPath: nutrient.path()] ?? value[keyPath: nutrient.amount]
        }
        return value
    }
}

extension NutritionLog {
    var isLeftOut: Bool { correction?.value?.counts == false }
    /// True until the person says whether an imported log counts.
    var isUndecided: Bool { isImported && correction?.value?.counts == nil }

    /// The log with its correction on top.
    var corrected: NutritionLog {
        guard let changes = correction?.value else { return self }
        var log = self
        log.value = value?.applying(changes)
        return log
    }
}

/// Finds the same food logged in two apps. It only points them out: the person decides which one counts.
struct FoodDuplicates {
    private struct Food {
        let log: NutritionLog<FoodValue>
        let value: FoodValue
        let time: Date
        let words: Set<String>

        init?(_ log: NutritionLog<FoodValue>) {
            guard let value = log.value else { return nil }
            self.log = log
            self.value = value
            time = JournalCoding.instant(value.loggedAt)
            words = Self.words(value.name)
        }

        private static func words(_ name: String?) -> Set<String> {
            let plain = (name ?? "").folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            let words = plain.split { !$0.isLetter && !$0.isNumber }
                .filter { $0.count > 2 && !["and", "the", "with"].contains($0) }
            return Set(words.map { $0.hasSuffix("s") ? String($0.dropLast()) : String($0) })
        }
    }

    private static let nearby: TimeInterval = 3600

    /// The closest likely duplicate of each food of one day, by id.
    static func find(in logs: [NutritionLog<FoodValue>]) -> [String: String] {
        guard logs.contains(where: \.isUndecided) else { return [:] }
        let foods = logs.compactMap(Food.init)
        var closest: [String: (id: String, gap: TimeInterval)] = [:]
        for (index, food) in foods.enumerated() {
            for other in foods[(index + 1)...] where isLikely(food, other) {
                let gap = abs(food.time.timeIntervalSince(other.time))
                for (id, match) in [(food.log.id, other.log.id), (other.log.id, food.log.id)]
                where gap < closest[id]?.gap ?? .infinity {
                    closest[id] = (match, gap)
                }
            }
        }
        return closest.mapValues(\.id)
    }

    private static func isLikely(_ first: Food, _ second: Food) -> Bool {
        guard first.log.isUndecided || second.log.isUndecided, comeFromDifferentApps(first, second) else { return false }
        // Snacks happen all day, so only their times can bring them together.
        let isSameMeal = first.value.meal == second.value.meal && ![nil, .snack].contains(first.value.meal)
        guard isSameMeal || abs(first.time.timeIntervalSince(second.time)) <= nearby else { return false }
        let isUnnamed = first.words.isEmpty || second.words.isEmpty
        guard let calories = first.value.caloriesKcal, let others = second.value.caloriesKcal else {
            return !isUnnamed && (first.words.isSubset(of: second.words) || second.words.isSubset(of: first.words))
        }
        // Apps measure the same food a little differently.
        return abs(calories - others) <= max(10, max(calories, others) * 0.1)
            && (isUnnamed || !first.words.isDisjoint(with: second.words))
    }

    private static func comeFromDifferentApps(_ first: Food, _ second: Food) -> Bool {
        first.log.isImported != second.log.isImported || first.value.sourceName != second.value.sourceName
    }
}
