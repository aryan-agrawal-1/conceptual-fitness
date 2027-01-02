import Foundation
import FoundationModels
import OSLog

/// Reads descriptions and pictures of meals with the Apple Intelligence model on this device. Nothing is sent anywhere.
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

    /// Pictures need the model that came with iOS 27.
    static var canReadPhotos: Bool {
        guard #available(iOS 27.0, *) else { return false }
        return isAvailable && SystemLanguageModel.default.capabilities.contains(.vision)
    }

    static func read(_ input: MealInput) async throws -> MealMention {
        switch input {
        case .text(let text): try await read(text).trustingMeal(in: text)
        // A picture does not say which meal it was.
        case .photo(let photo): MealMention(foods: try await read(photo).foods)
        }
    }

    private static func read(_ photo: MealPhoto) async throws -> MealMention {
        guard #available(iOS 27.0, *), canReadPhotos else { throw Failure.unavailable }
        let prompt = Prompt {
            "List the foods and drinks in this picture."
            Attachment(photo.image)
        }
        return try await respond(to: prompt, as: ReadMeal.self, instructions: """
        You list the foods and drinks that can be seen in a picture of a meal, with how much of each there is.
        List only what is clearly there. Leave out empty plates, packaging and decoration. List nothing when there is no food.
        Keep a dish together as one food, such as lasagne. Name each food as it is eaten, such as "cooked rice".
        Judge weights from the size of the plate, cutlery and glasses.
        """).mention
    }

    private static func read(_ text: String) async throws -> MealMention {
        guard #available(iOS 26.0, *) else { throw Failure.unavailable }
        return try await respond(to: Prompt("Description: \(text.prefix(longestText))"), as: ReadMeal.self, instructions: """
        You list the foods and drinks in a description of a meal. List each one once and never add any that were not mentioned.
        Keep a dish together as one food. Split foods that are only served together, such as eggs on toast.
        Name each food as it was eaten, so rice is "cooked rice" and an apple is "apple".
        """).mention
    }

    static func estimate(_ food: FoodMention) async throws -> [Nutrient: Double] {
        guard #available(iOS 26.0, *) else { throw Failure.unavailable }
        let name = [food.brand, food.name].compactMap(\.self).joined(separator: " ")
        return try await respond(
            to: Prompt("Food: \(name)"), as: ReadNutrition.self,
            instructions: "You estimate the typical nutrition of 100 g of a food as it is eaten."
        ).per100
    }

    /// Tries twice, because the first request after the model loads can fail.
    @available(iOS 26.0, *)
    private static func respond<Reply: Generable>(to prompt: Prompt, as reply: Reply.Type, instructions: String) async throws -> Reply {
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
    @Guide(description: "The food in a few plain words, without its amount or brand")
    let name: String
    @Guide(description: "The brand or restaurant, only if it was mentioned")
    let brand: String?
    @Guide(description: "How many of the unit, such as 2 for two slices or 0.5 for half a cup. 1 when no amount is given")
    let quantity: Double
    @Guide(description: "What the quantity counts, in the singular, such as slice, cup, tablespoon, bowl, g or ml. Empty for whole foods, such as 2 eggs")
    let unit: String
    @Guide(description: "The typical weight in grams of the whole quantity together")
    let totalGrams: Double

    /// Nil without a name. Amounts that make no sense are dropped rather than logged.
    var mention: FoodMention? {
        func clean(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let name = clean(name), brand = brand.map(clean) ?? ""
        guard !name.isEmpty else { return nil }
        return FoodMention(
            name: name, brand: brand.isEmpty || ["none", "null"].contains(brand.lowercased()) ? nil : brand,
            quantity: quantity > 0 && quantity <= FoodAmount.mostGrams ? quantity : 1, unit: clean(unit),
            grams: totalGrams > 0 && totalGrams <= FoodAmount.mostGrams ? totalGrams : nil
        )
    }
}

@available(iOS 26.0, *)
@Generable
struct ReadNutrition {
    @Guide(description: "Protein in grams per 100 g", .range(0...100))
    let protein: Double
    @Guide(description: "Carbohydrate in grams per 100 g", .range(0...100))
    let carbs: Double
    @Guide(description: "Fat in grams per 100 g", .range(0...100))
    let fat: Double
    @Guide(description: "Energy in kilocalories per 100 g", .range(0...900))
    let calories: Double

    /// Nothing when 100 g would hold more than 100 g.
    var per100: [Nutrient: Double] {
        protein + carbs + fat > 100 ? [:] : [.calories: calories, .protein: protein, .carbs: carbs, .fat: fat]
    }
}
