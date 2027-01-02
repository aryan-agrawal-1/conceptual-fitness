import Foundation
import FoundationModels
import OSLog

/// Reads descriptions of meals with the Apple Intelligence model on this device. Nothing is sent anywhere.
@MainActor
enum MealReader {
    enum Failure: Error {
        case unavailable
    }

    static let longestText = 600
    private static let logger = Logger(subsystem: "ConceptualFitness", category: "MealLog")

    /// False on devices and systems without Apple Intelligence, and while it is off or still downloading.
    static var isAvailable: Bool {
        guard #available(iOS 26.0, *) else { return false }
        return SystemLanguageModel.default.isAvailable && SystemLanguageModel.default.supportsLocale()
    }

    static func read(_ text: String) async throws -> MealMention {
        guard #available(iOS 26.0, *) else { throw Failure.unavailable }
        return try await respond(to: "Description: \(text.prefix(longestText))", as: ReadMeal.self, instructions: """
        You list the foods and drinks that someone says they had. Use the words of the description, and keep brand names.
        List each one once. Never add a food that is not in the description. The list is empty when no food is mentioned.
        Keep a dish together as one food. Split foods that are only served together.
        """).mention
    }

    static func estimate(_ food: FoodMention) async throws -> [Nutrient: Double] {
        guard #available(iOS 26.0, *) else { throw Failure.unavailable }
        return try await respond(to: "Food: \(food.name)", as: ReadNutrition.self, instructions: """
        You estimate what 100 g of a food holds as it is eaten. Most cooked dishes and drinks are mostly water.
        Typical values for 100 g:
        Beef stew: water 77, protein 8, carbs 7, fat 5, alcohol 0
        Milk: water 89, protein 3, carbs 5, fat 3, alcohol 0
        Macaroni cheese: water 66, protein 7, carbs 19, fat 7, alcohol 0
        Pizza: water 45, protein 11, carbs 33, fat 10, alcohol 0
        Green salad: water 94, protein 1, carbs 3, fat 0, alcohol 0
        Wine: water 87, protein 0, carbs 3, fat 0, alcohol 10
        """).per100
    }

    /// Tries twice, because the first request after the model loads can fail.
    @available(iOS 26.0, *)
    private static func respond<Reply: Generable>(to prompt: String, as reply: Reply.Type, instructions: String) async throws -> Reply {
        guard SystemLanguageModel.default.isAvailable else { throw Failure.unavailable }
        func ask() async throws -> Reply {
            let session = LanguageModelSession(instructions: instructions)
            return try await session.respond(to: prompt, generating: reply, options: GenerationOptions(sampling: .greedy)).content
        }
        do {
            return try await ask()
        } catch let error where InsightsConnection.isCancellation(error) {
            throw error
        } catch {
            logger.error("Meal model failed; reason=\(reason(error), privacy: .public)")
            try Task.checkCancellation()
            return try await ask()
        }
    }

    static func message(for error: any Error) -> String {
        if case Failure.unavailable = error { return "Apple Intelligence isn’t ready. Try again later." }
        return "That couldn’t be read. Try again, or use other words."
    }

    /// The kind of error only, because its details can quote the description.
    static func reason(_ error: any Error) -> String {
        let label = Mirror(reflecting: error).children.first?.label
        return [String(describing: type(of: error)), label].compactMap(\.self).joined(separator: ".")
    }
}

@available(iOS 26.0, *)
@Generable
struct ReadMeal {
    @Generable
    enum Time: String {
        case breakfast, lunch, dinner, snack
    }

    @Guide(description: "Each food and drink, in the order it was mentioned", .maximumCount(15))
    let foods: [ReadFood]
    @Guide(description: "The meal, only if the description names it")
    let meal: Time?

    var mention: MealMention {
        MealMention(foods: foods.compactMap(\.mention), meal: meal.flatMap { Meal(rawValue: $0.rawValue) })
    }
}

@available(iOS 26.0, *)
@Generable
struct ReadFood {
    @Guide(description: "The food in the words of the description, without its amount")
    let name: String
    @Guide(description: "How many of the unit, such as 2 for two slices or 0.5 for half a cup. 1 when no amount is given")
    let quantity: Double
    @Guide(description: "What the quantity counts. whole when foods are only counted", .anyOf(ReadFood.units))
    let unit: String
    @Guide(description: """
    The typical weight in grams of one unit. An egg is 50, a slice of bread 35, a biscuit 15, butter for one slice 7, a burger 220, \
    a bag of crisps 30, a mug or glass 250, a side dish 100, a bowl or plate 350
    """)
    let gramsEach: Double

    static let units = [
        "whole", "piece", "slice", "small", "medium", "large", "cup", "tablespoon", "teaspoon", "handful", "glass", "pint", "can",
        "bottle", "bag", "bowl", "plate", "serving", "scoop", "g", "ml", "oz"
    ]

    /// Nil without a name. Amounts that make no sense are dropped rather than logged.
    var mention: FoodMention? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let quantity = quantity > 0 && quantity <= FoodAmount.mostGrams ? quantity : 1
        let grams = quantity * gramsEach
        return FoodMention(
            name: name, quantity: quantity, unit: unit == "whole" ? "" : unit,
            grams: grams > 0 && grams <= FoodAmount.mostGrams ? grams : nil
        )
    }
}

@available(iOS 26.0, *)
@Generable
struct ReadNutrition {
    @Guide(description: "Grams of water", .range(0...100))
    let water: Double
    @Guide(description: "Grams of protein", .range(0...100))
    let protein: Double
    @Guide(description: "Grams of carbohydrate", .range(0...100))
    let carbs: Double
    @Guide(description: "Grams of fat", .range(0...100))
    let fat: Double
    @Guide(description: "Grams of alcohol", .range(0...100))
    let alcohol: Double

    /// Calories are worked out, so that they always fit the rest. Nothing when 100 g would hold more than 100 g.
    var per100: [Nutrient: Double] {
        guard protein + carbs + fat + alcohol <= 100 else { return [:] }
        return [.calories: 4 * protein + 4 * carbs + 9 * fat + 7 * alcohol, .protein: protein, .carbs: carbs, .fat: fat]
    }
}
