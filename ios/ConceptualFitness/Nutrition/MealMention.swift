import Foundation

/// A food someone said they had, before it is looked up.
struct FoodMention: Equatable, Sendable {
    var name: String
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

    /// Checks what the model read against the description, because it can invent foods, lose weights and guess the meal.
    func checked(against text: String) -> MealMention {
        let said = MealText(text)
        var meal = MealMention(foods: foods.filter { said.mentions($0.name) }, meal: said.namesMeal ? meal : nil)
        for index in meal.foods.indices { meal.foods[index].takeAmountFromName() }
        // A weight that nobody said is no more than a guess.
        for index in meal.foods.indices where ["g", "ml", "oz"].contains(meal.foods[index].unit) {
            meal.foods[index].quantity = 1
            meal.foods[index].unit = "serving"
            meal.foods[index].grams = nil
        }
        for (weight, index) in said.weights(of: meal.foods.map(\.name)) {
            meal.foods[index].quantity = weight.quantity
            meal.foods[index].unit = weight.unit
        }
        for (count, index) in said.counts(of: meal.foods.map(\.name)) where meal.foods[index].statedGrams() == nil || count.unit == nil {
            meal.foods[index].take(count)
        }
        for index in meal.foods.indices where meal.foods[index].statedGrams() == nil {
            if said.isMilkInHotDrink(meal.foods[index].name) {
                meal.foods[index].quantity = 1
                meal.foods[index].unit = "splash"
                meal.foods[index].grams = DefaultPortions.gramsEach(for: meal.foods[index].name, unit: "splash")
            } else {
                meal.foods[index].calibratePortion()
            }
        }
        return meal
    }

    private static let drinkWords: Set<String> = [
        "water", "tea", "coffee", "latte", "cappuccino", "americano", "espresso", "juice",
        "milk", "wine", "beer", "lager", "cider", "soda", "cola", "smoothie", "shake", "drink"
    ]
    private static let plateUnits: Set<String> = ["", "serving", "plate", "bowl", "portion"]

    func checkedForPhoto(subject: String = "") -> MealMention {
        var seen: Set<String> = []
        var kept: [FoodMention] = []
        for var food in foods {
            food.takeAmountFromName()
            food.calibratePortion()
            let key = FoodRanking.words(food.name).joined(separator: " ")
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            kept.append(food)
        }
        let plateIndices = kept.indices.filter { index in
            let food = kept[index]
            let words = Set(FoodRanking.words(food.name))
            guard words.isDisjoint(with: Self.drinkWords) else { return false }
            let unit = FoodRanking.words(food.unit).joined(separator: " ")
            return Self.plateUnits.contains(unit) && (food.grams ?? 0) >= 280
        }
        if plateIndices.count >= 2 {
            let combined = plateIndices.reduce(0.0) { $0 + (kept[$1].grams ?? 0) }
            if combined > 600 {
                let target = 450.0
                let scale = target / combined
                for index in plateIndices {
                    if let grams = kept[index].grams {
                        kept[index].grams = (grams * scale / 5).rounded() * 5
                    }
                }
            }
        }
        return MealMention(foods: kept, meal: meal)
    }
}

/// The plain facts in a description that need no model.
struct MealText {
    struct Weight: Equatable {
        let quantity: Double
        let unit: String
    }

    /// An amount the model often misses. The unit is nil when it only says how many.
    struct Count: Equatable {
        let quantity: Double
        var unit: String?
        /// The usual weight of one, for units that hold about the same of most foods.
        var gramsEach: Double?
    }

    private static let unitGrams: [String: Double] = [
        "cup": 200, "mug": 250, "glass": 250, "tablespoon": 15, "teaspoon": 5, "handful": 30,
        "splash": 30, "pat": 10, "scoop": 30, "bar": 50, "bowl": 300, "plate": 300
    ]
    private static let unitAliases: [String: String] = [
        "dash": "splash", "drop": "splash", "drizzle": "splash", "knob": "pat",
        "tin": "can", "packet": "bag", "tbsp": "tablespoon", "tsp": "teaspoon"
    ]
    private static let counts: [String: Double] = [
        "a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6,
        "seven": 7, "eight": 8, "nine": 9, "ten": 10
    ]

    private struct Part {
        let text: String
        let words: [String]
        let weight: Weight?
        let count: Count?
    }

    private let rawText: String
    private let parts: [Part]
    let namesMeal: Bool

    init(_ text: String) {
        let text = text.lowercased()
        rawText = text
        namesMeal = text.contains(/\b(breakfast|brunch|lunch|dinner|supper|snack)/)
            && !text.contains(/\b(skip\w*|miss\w*|no|without) (breakfast|brunch|lunch|dinner|supper)/)
        let joined = text.replacing(
            /[,;]\s+(?=(?:(?:about|around|roughly|maybe) )?\d+(?:[.,]\d+)? ?(?:pieces?|g|grams?|ml)\s*(?:[,;.]|and\b|with\b|$))/, with: " "
        )
        parts = joined.split(separator: /[,;\n]\s|\b(?:and|with|then|plus)\b/).map { part in
            let weight = part.firstMatch(
                of: /(?:(\d+) ?[x×] ?)?(\d+(?:[.,]\d+)?) ?(kg|kilos?|g|grams?|grammes?|ml|millilit(?:re|er)s?|cl|l|lit(?:re|er)s?|fl oz|oz|ounces?|lbs?|pounds?)\b/
            ).flatMap { match -> Weight? in
                guard let size = Double(match.2.replacing(",", with: ".")), size > 0 else { return nil }
                return Weight(quantity: size * (match.1.flatMap { Double($0) } ?? 1), unit: String(match.3))
            }
            return Part(text: part.trimmingCharacters(in: .whitespacesAndNewlines), words: FoodRanking.words(String(part)), weight: weight, count: weight == nil ? Self.count(in: part) : nil)
        }
    }

    private static func count(in part: Substring) -> Count? {
        if let match = part.firstMatch(of: /(?:(\d+) )?\b(\d)\/(\d)\b/), let top = Double(match.2), let bottom = Double(match.3), bottom > 0 {
            return Count(quantity: (match.1.flatMap { Double($0) } ?? 0) + top / bottom)
        }
        if part.contains(/\bcouple\b/) { return Count(quantity: 2) }
        if let match = part.firstMatch(of: /\b(\d+) pieces?\b/), let pieces = Double(match.1), pieces > 0 {
            return Count(quantity: pieces, unit: "piece")
        }
        if let match = part.firstMatch(
            of: /\b(half )?(a|an|one|two|three|four|five|six|seven|eight|nine|ten|\d+(?:\.\d+)?) (cup|mug|glass|tablespoon|tbsp|teaspoon|tsp|handful|splash|dash|drop|drizzle|pat|knob|bowl|plate|slice|can|tin|bottle|bag|packet|bar|scoop|rasher|patty|fillet)(?:e?s)?\b/
        ), let number = counts[String(match.2)] ?? Double(match.2), number > 0 {
            let rawUnit = String(match.3)
            let unit = unitAliases[rawUnit] ?? rawUnit
            return Count(quantity: match.1 == nil ? number : number / 2, unit: unit, gramsEach: unitGrams[unit])
        }
        return nil
    }

    func isMilkInHotDrink(_ foodName: String) -> Bool {
        let words = Set(FoodRanking.words(foodName))
        guard !words.isDisjoint(with: ["milk", "cream"]) else { return false }
        guard words.isSubset(of: ["milk", "cream", "oat", "soy", "soya", "almond", "coconut", "whole", "semi", "skimmed", "skim", "full", "fat", "low", "reduced", "single", "double", "heavy", "half", "and", "dairy", "cow", "splash", "dash", "drop"]) else {
            return false
        }
        guard rawText.contains(/\b(tea|coffee|espresso|americano|chai|matcha|earl grey)\b/) else { return false }
        return !rawText.contains(/\b(glass|cup|mug|pint|bottle|carton|bowl)\s+of\s+(?:(?:whole|semi|skimmed|skim|oat|soy|soya|almond|coconut|full|low|reduced|fat|single|double|heavy|cold|warm|hot|fresh)[\s-]+){0,3}(?:milk|cream)\b/)
    }

    private static let wordsWithoutFood: Set<String> = [
        "a", "an", "the", "i", "had", "have", "ate", "just", "for", "my", "at", "in", "on", "as", "of", "some", "after", "before", "later",
        "today", "yesterday", "morning", "afternoon", "evening", "night", "home", "work", "gym",
        "breakfast", "brunch", "lunch", "dinner", "supper", "snack"
    ]

    /// The parts that none of these foods came from, or nil when nothing was passed over.
    func missed(by foods: [String]) -> String? {
        let missed = parts.filter { part in
            !foods.contains { matches($0, in: part) > 0 } && !Self.wordsWithoutFood.isSuperset(of: part.words)
                && !part.text.contains(/\b(no|not|without|skip\w*|miss\w*)\b|n['’]t\b/)
        }
        return missed.isEmpty ? nil : missed.map(\.text).joined(separator: ", ")
    }

    func mentions(_ food: String) -> Bool { parts.contains { matches(food, in: $0) > 0 } }

    /// Each weight goes to the food that is named next to it.
    func weights(of foods: [String]) -> [(weight: Weight, food: Int)] { assign(\.weight, to: foods).map { ($0.0, $0.1) } }

    func counts(of foods: [String]) -> [(count: Count, food: Int)] { assign(\.count, to: foods).map { ($0.0, $0.1) } }

    private func assign<Amount>(_ amount: KeyPath<Part, Amount?>, to foods: [String]) -> [(Amount, Int)] {
        var left = Set(foods.indices)
        return parts.compactMap { part in
            guard let amount = part[keyPath: amount],
                  let best = left.sorted().max(by: { matches(foods[$0], in: part) < matches(foods[$1], in: part) }),
                  matches(foods[best], in: part) > 0
            else { return nil }
            left.remove(best)
            return (amount, best)
        }
    }

    private func matches(_ food: String, in part: Part) -> Int {
        Set(FoodRanking.words(food)).subtracting(FoodRanking.preparationWords).count { word in
            part.words.contains { Self.isSame($0, word) }
        }
    }

    /// Allows for typing mistakes, and for short forms such as "spag".
    private static func isSame(_ first: String, _ second: String) -> Bool {
        if first == second { return true }
        guard min(first.count, second.count) >= 4 else { return false }
        return first.hasPrefix(second) || second.hasPrefix(first)
            || (min(first.count, second.count) >= 5 && distance(Array(first), Array(second)) <= 2)
    }

    private static func distance(_ first: [Character], _ second: [Character]) -> Int {
        var row = Array(0...second.count)
        for (i, a) in first.enumerated() {
            var corner = row[0]
            row[0] = i + 1
            for (j, b) in second.enumerated() {
                let above = row[j + 1]
                row[j + 1] = min(above + 1, row[j] + 1, corner + (a == b ? 0 : 1))
                corner = above
            }
        }
        return row[second.count]
    }
}

extension FoodMention {
    private static let numbers: [String: Double] = [
        "a": 1, "an": 1, "of": 1, "half": 0.5, "one": 1, "two": 2, "couple": 2, "three": 3, "four": 4, "five": 5, "six": 6,
        "seven": 7, "eight": 8, "nine": 9, "ten": 10, "dozen": 12
    ]
    private static let sizes: Set<String> = ["small", "medium", "large"]
    private static let heaviestPiece = 200.0

    fileprivate mutating func take(_ count: MealText.Count) {
        if let unit = count.unit, unit != self.unit || (grams ?? 0) / quantity > Self.heaviestPiece {
            self.unit = unit
            if let each = DefaultPortions.gramsEach(for: name, unit: unit) ?? count.gramsEach {
                grams = each * count.quantity
            }
        } else {
            grams = grams.map { $0 / quantity * count.quantity }
        }
        quantity = count.quantity
    }

    fileprivate mutating func calibratePortion() {
        guard let expected = DefaultPortions.gramsEach(for: name, unit: unit) else { return }
        guard let current = grams, current > 0 else {
            grams = expected * quantity
            return
        }
        let currentEach = current / max(quantity, 0.01)
        if max(currentEach / expected, expected / currentEach) >= 1.3 {
            grams = expected * quantity
        }
    }

    fileprivate mutating func takeAmountFromName() {
        var words = name.split(whereSeparator: \.isWhitespace).map(String.init)
        var amount: Double?
        while words.count > 1, words[1].lowercased() != "fat",
              let number = Self.numbers[words[0].lowercased()] ?? Double(words[0]), number > 0 {
            amount = (amount ?? 1) * number
            words.removeFirst()
        }
        if words.count > 1, Self.sizes.contains(words[0].lowercased()), ["", "piece"].contains(unit) {
            unit = words.removeFirst().lowercased()
        }
        name = words.joined(separator: " ")
        if let amount, quantity == 1 {
            quantity = amount
            grams = grams.map { $0 * amount }
        }
    }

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
        if case .estimate = food.id, let portion = food.portions.first {
            amount.portion = portion
            amount.text = ProfileInput.number(quantity)
            return (amount, true)
        }
        if case .logged = food.id, let portion = food.portions.first {
            amount.portion = portion
            amount.text = ProfileInput.number(quantity)
            return (amount, !isVague)
        }
        if let portion = portion(in: food) {
            // A portion can already be several, as in "10 fries".
            let size = Self.count(in: portion.name)
            amount.portion = portion
            amount.text = ProfileInput.number((quantity / size * 100).rounded() / 100)
            // A piece can be a floret or a whole head, so the guess decides when they are far apart.
            if isVague, let grams, let listed = amount.grams, grams > 0, max(grams / listed, listed / grams) > 4 {
                weigh(grams)
                return (amount, true)
            }
            return (amount, false)
        }
        if let grams, grams > 0 {
            weigh(grams)
            return (amount, true)
        }
        if let fallback = DefaultPortions.gramsEach(for: name, unit: unit) {
            weigh(fallback * quantity)
            return (amount, true)
        }
        return (amount, true)
    }

    private var isVague: Bool { ["", "piece", "serving"].contains(unitWords.joined(separator: " ")) }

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
            [FoundFood.Portion(name: unit.isEmpty ? "1 portion" : "1 \(unit)", grams: grams)]
        } ?? []
        return FoundFood(id: .estimate(UUID()), name: title, per100: per100, portions: portions, origin: origin)
    }
}

enum DefaultPortions {
    static func gramsEach(for foodName: String, unit: String) -> Double? {
        let words = Set(FoodRanking.words(foodName))
        let unit = FoodRanking.words(unit).first ?? ""
        switch unit {
        case "splash", "dash", "drop", "drizzle":
            if !words.isDisjoint(with: ["oil", "syrup", "honey", "sauce", "dressing", "vinegar", "ketchup", "mayo", "mayonnaise"]) {
                return 15
            }
            return 30
        case "pat", "knob":
            return 10
        case "slice":
            if words.contains("pizza") { return 110 }
            if !words.isDisjoint(with: ["bread", "toast", "sourdough", "baguette", "rye"]) { return 36 }
            if !words.isDisjoint(with: ["cheese", "cheddar", "mozzarella", "swiss", "ham", "turkey", "salami", "bacon"]) { return 25 }
            if !words.isDisjoint(with: ["cake", "pie", "tart", "cheesecake", "brownie"]) { return 85 }
            return nil
        case "plate":
            if words.contains("egg") { return 180 }
            if words.contains("salad") { return 150 }
            return 300
        case "bowl":
            if !words.isDisjoint(with: ["porridge", "oatmeal", "oat"]) { return 250 }
            if !words.isDisjoint(with: ["cereal", "granola", "muesli", "cornflake", "bran"]) { return 45 }
            if words.contains("salad") { return 150 }
            if !words.isDisjoint(with: ["yogurt", "yoghurt", "fruit", "berry"]) { return 180 }
            if words.contains("rice") { return 200 }
            return 300
        case "can", "tin":
            if words.contains("bean") { return 400 }
            if !words.isDisjoint(with: ["tuna", "sardine", "mackerel", "salmon"]) { return 140 }
            if words.contains("soup") { return 400 }
            return 330
        case "mug":
            return 250
        case "scoop":
            if !words.isDisjoint(with: ["protein", "whey", "casein", "collagen", "powder"]) { return 30 }
            if !words.isDisjoint(with: ["ice", "gelato", "sorbet"]) { return 65 }
            return 30
        case "bar":
            return 50
        case "rasher":
            return 25
        case "fillet":
            return 140
        case "patty":
            return 115
        default:
            return nil
        }
    }
}
