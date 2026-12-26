/// Puts the portions that are easiest to judge by eye first: whole foods, then pieces, then cups and spoons, then weights.
struct PortionOrder {
    private enum Ease: Int {
        case medium, wholeFood, small, large, otherSize, piece, serving, other, denseSpoon, cup, spoon, liquid, weight, length
    }

    /// Few people eat more than this at once, so whole pizzas and loaves come after their slices.
    private static let mostGrams = 400.0
    /// Oils, butters and spreads are used by the spoon.
    private static let denseCalories = 500.0
    private let foodWords: Set<String>
    private let isDense: Bool

    init(food: String, calories: Double?) {
        foodWords = Set(FoodRanking.words(food))
        isDense = (calories ?? 0) >= Self.denseCalories
    }

    /// Equally easy portions stay in the order their source gave them.
    func sorted(_ portions: [FoundFood.Portion]) -> [FoundFood.Portion] {
        portions.enumerated().map { (portion: $1, score: score($1), offset: $0) }
            .sorted { ($0.score, $0.offset) < ($1.score, $1.offset) }
            .map { $0.portion }
    }

    private func score(_ portion: FoundFood.Portion) -> Int {
        ease(portion).rawValue + (portion.grams > Self.mostGrams ? 100 : 0)
    }

    private func ease(_ portion: FoundFood.Portion) -> Ease {
        // The first word after the number is the unit, as in "1 cup, sliced".
        guard let unit = FoodRanking.words(portion.name).first(where: { $0.contains(where: \.isLetter) }) else { return .other }
        switch unit {
        case "medium", "regular": return .medium
        case "small": return .small
        case "large": return .large
        case "extra", "mini", "miniature", "jumbo": return .otherSize
        case "slice", "piece": return .piece
        case "serving", "nlea": return .serving
        case "cup": return .cup
        case "tbsp", "tablespoon", "tsp", "teaspoon": return isDense ? .denseSpoon : .spoon
        case "fl", "fluid", "pint", "quart", "gallon", "liter", "ml": return .liquid
        case "oz", "ounce", "lb", "pound": return .weight
        case "inch", "cubic": return .length
        default: return foodWords.contains(unit) ? .wholeFood : .other
        }
    }
}
