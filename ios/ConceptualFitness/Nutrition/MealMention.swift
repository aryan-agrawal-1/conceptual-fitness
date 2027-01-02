import Foundation

/// A food someone said they had, before it is looked up.
struct FoodMention: Equatable, Sendable {
    var name: String
    var brand: String?
    var quantity = 1.0
    /// What the quantity counts, such as "slice" or "g". Empty when whole foods are counted.
    var unit = ""
    /// A guess at the weight of all of it.
    var grams: Double?
}

enum MealInput: Sendable {
    case text(String)
    case photo(MealPhoto)

    /// How the server names foods that came from it.
    var origin: String {
        switch self {
        case .text: "text"
        case .photo: "photo"
        }
    }
}

struct MealMention: Equatable, Sendable {
    var foods: [FoodMention]
    var meal: Meal?

    /// Keeps a meal only when the description names one, because the model likes to fill it in.
    func trustingMeal(in text: String) -> MealMention {
        let namesMeal = text.lowercased().contains(/\b(breakfast|brunch|lunch|dinner|supper|tea ?time|snack)/)
        return namesMeal ? self : MealMention(foods: foods)
    }
}

extension FoodMention {
    /// Units that are always the same weight. Millilitres count as grams, as they do for drinks measured by weight.
    private static let weights: [String: Double] = [
        "g": 1, "gram": 1, "gramme": 1, "kg": 1000, "kilo": 1000, "kilogram": 1000, "mg": 0.001,
        "oz": 28.35, "ounce": 28.35, "lb": 453.6, "pound": 453.6,
        "ml": 1, "millilitre": 1, "milliliter": 1, "cl": 10, "l": 1000, "litre": 1000, "liter": 1000,
        "fl oz": 29.57, "fluid ounce": 29.57
    ]
    private static let measures: Set<String> = [
        "cup", "tbsp", "tablespoon", "tsp", "teaspoon", "fl", "fluid", "pint", "quart", "gallon", "liter", "ml", "oz", "ounce",
        "lb", "pound", "g", "gram", "inch", "cubic", "serving"
    ]
    private static let sameUnits = ["tbsp": "tablespoon", "tsp": "teaspoon", "pc": "piece", "portion": "serving"]

    private var unitWords: [String] { Self.plainWords(unit) }

    private static func plainWords(_ text: String) -> [String] { FoodRanking.words(text).map { sameUnits[$0] ?? $0 } }

    /// The weight that was said, or nil when the unit is not a weight.
    func statedGrams(isUK: Bool = Locale.current.region?.identifier == "GB") -> Double? {
        let unit = FoodRanking.words(unit).joined(separator: " ")
        if unit == "pint" { return quantity * (isUK ? 568 : 473) }
        return Self.weights[unit].map { quantity * $0 }
    }

    /// How much of `food` was had, and whether its weight is a guess.
    func amount(of food: FoundFood) -> (amount: FoodAmount, isGuess: Bool) {
        var amount = FoodAmount(for: food)
        func weigh(_ grams: Double) {
            amount.portion = nil
            amount.text = ProfileInput.number(grams < 10 ? (grams * 10).rounded() / 10 : grams.rounded())
        }
        if let stated = statedGrams() {
            weigh(stated)
            return (amount, false)
        }
        if let portion = portion(in: food) {
            // A portion can already be several, as in "10 fries".
            let size = Self.count(in: portion.name)
            amount.portion = portion
            amount.text = ProfileInput.number((quantity / size * 100).rounded() / 100)
            return (amount, false)
        }
        if let grams, grams > 0 {
            weigh(grams)
            return (amount, true)
        }
        return (amount, true)
    }

    private func portion(in food: FoundFood) -> FoundFood.Portion? {
        let wanted = Set(unitWords)
        if !wanted.isEmpty, let match = food.portions.first(where: { wanted.isSubset(of: Self.plainWords($0.name)) }) { return match }
        // "2 eggs" and "2 pieces" mean whole ones. "2 bowls" does not.
        let countsWhole = wanted.isEmpty || wanted == ["piece"] || wanted.isSubset(of: FoodRanking.words(name))
        guard countsWhole || wanted == ["serving"] else { return nil }
        return food.portions.first { portion in
            guard let unit = Self.plainWords(portion.name).first(where: { $0.contains(where: \.isLetter) }) else { return false }
            return !Self.measures.contains(unit)
        } ?? (quantity == 1 ? food.portions.first { Self.plainWords($0.name).contains("serving") } : nil)
    }

    private static func count(in portion: String) -> Double {
        let count = portion.split(separator: " ").first.flatMap { Double($0) } ?? 1
        return count > 0 ? count : 1
    }

    /// The name as it is logged.
    var title: String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    /// The food with amounts nobody measured, or none when they could not be estimated.
    func estimated(per100: [Nutrient: Double], origin: String = "estimate") -> FoundFood {
        let isWeight = statedGrams() != nil
        let each = grams.flatMap { quantity > 0 && $0 > 0 ? $0 / quantity : nil }
        let portions = isWeight ? [] : each.map { grams in
            [FoundFood.Portion(name: unit.isEmpty ? "1 whole" : "1 \(unit)", grams: grams)]
        } ?? []
        return FoundFood(id: .estimate(UUID()), name: title, brand: brand, per100: per100, portions: portions, origin: origin)
    }
}
