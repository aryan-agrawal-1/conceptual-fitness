import Foundation
import FoundationModels
import OSLog

/// Reads descriptions and pictures of meals with the Apple Intelligence model on this device. Nothing is sent anywhere.
@MainActor
enum MealReader {
    enum Failure: Error {
        case unavailable, unclearPicture, shopShelf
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
        case .text(let text): try await read(text)
        // A picture does not say which meal it was.
        case .photo(let photo): MealMention(foods: try await read(photo).foods)
        }
    }

    private static func read(_ photo: MealPhoto) async throws -> MealMention {
        guard #available(iOS 27.0, *), canReadPhotos else { throw Failure.unavailable }
        let text = await PhotoTextReader.read(photo.image)
        if text.isShopShelf { throw Failure.shopShelf }
        let look = Prompt {
            if let hint = text.packagingHint {
                "What does this picture show? Visible text in the picture: \(hint)"
            } else {
                "What does this picture show?"
            }
            Attachment(photo.image)
        }
        let seen = try await respond(to: look, as: ReadSubject.self, instructions: """
        You say what a picture shows, whether there is a meal or single food item to eat or drink, whether it is a shop shelf, and whether it is sharp.
        """)
        if seen.isShopDisplay { throw Failure.shopShelf }
        guard seen.showsFood else { return MealMention(foods: []) }
        guard seen.isSharp else { throw Failure.unclearPicture }
        let prompt = Prompt {
            if let hint = text.packagingHint {
                "List the foods and drinks in this picture of \(seen.subject). Visible text on packaging: \(hint)"
            } else {
                "List the foods and drinks in this picture of \(seen.subject)."
            }
            Attachment(photo.image)
        }
        return try await respond(to: prompt, as: ReadPicture.self, instructions: """
        You list the foods and drinks that can be seen in a picture of a meal, with how much of each there is.
        List only what is clearly there. Leave out empty plates, packaging and decoration.
        List a mixed dish once by its own name at about 350 g, and leave out what it is made of.
        If you split a plated dish into parts such as pasta and sauce, split the weight between them so the whole plate adds up to about 350 to 500 g, never 350 g for each part.
        Count individual items such as eggs, sausages or slices carefully. Name each food as it is eaten, such as "cooked rice".
        Judge weights from the size of the plate, cutlery and glasses.
        """).mention.checkedForPhoto(subject: seen.subject)
    }

    private static func read(_ text: String) async throws -> MealMention {
        guard #available(iOS 26.0, *) else { throw Failure.unavailable }
        return try await respond(to: Prompt("Description: \(text.prefix(longestText))"), as: ReadMeal.self, instructions: """
        You list the foods and drinks that someone says they had. Copy each name from the description, with its brand.
        List each one once, and leave out what they did not have. Never add a food that is not in the description.
        The list is empty only when no food or drink is mentioned.
        Keep a dish together as one food. Split foods that are only served together.
        """).mention
    }

    static func ingredients(of food: FoodMention) async throws -> [IngredientEstimate] {
        guard #available(iOS 26.0, *) else { throw Failure.unavailable }
        return try await respond(to: Prompt("Dish: \(food.name)"), as: ReadIngredients.self, instructions: """
        Break a dish into 2 to 5 simple everyday ingredients with approximate cooked weights in grams for one normal serving.
        Use plain ingredient names such as "chicken breast", "tomato sauce", "cooked white rice", "butter", "cream", "bread", "cheese".
        Leave the list empty if it is already a single simple ingredient or not a food.
        """).items
    }

    static func estimate(_ food: FoodMention) async throws -> [Nutrient: Double] {
        guard #available(iOS 26.0, *) else { throw Failure.unavailable }
        return try await respond(to: Prompt("Food: \(food.name)"), as: ReadNutrition.self, instructions: """
        You estimate what 100 g of a food holds as it is eaten. Most cooked dishes and drinks are mostly water.
        Typical values for 100 g:
        Fried bacon: water 30, protein 34, carbs 1, fat 35, alcohol 0
        Cheddar cheese: water 37, protein 25, carbs 1, fat 33, alcohol 0
        Bread: water 38, protein 9, carbs 48, fat 3, alcohol 0
        Baked beans: water 73, protein 5, carbs 16, fat 1, alcohol 0
        Beef stew: water 77, protein 8, carbs 7, fat 5, alcohol 0
        Milk: water 89, protein 3, carbs 5, fat 3, alcohol 0
        Macaroni cheese: water 66, protein 7, carbs 19, fat 7, alcohol 0
        Pizza: water 45, protein 11, carbs 33, fat 10, alcohol 0
        Green salad: water 94, protein 1, carbs 3, fat 0, alcohol 0
        Apple juice: water 88, protein 0, carbs 11, fat 0, alcohol 0
        Wine: water 87, protein 0, carbs 3, fat 0, alcohol 10
        """).per100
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
        if case Failure.unclearPicture = error { return "That picture is too blurry." }
        if case Failure.shopShelf = error { return "That looks like a shop shelf. Take a photo of a meal, or scan a barcode." }
        return "That couldn’t be read. Try again."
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
    @Guide(description: "The food in the words of the description, without numbers, sizes or units in front of it")
    let name: String
    @Guide(description: "How many of the unit, such as 2 for two slices, 3 for three eggs or 0.5 for half of something. 1 when no amount is given")
    let quantity: Double
    @Guide(description: "What the quantity counts. whole when foods are only counted", .anyOf(ReadFood.units))
    let unit: String
    @Guide(description: """
    The typical weight in grams of one unit. An egg is 50, a plate of scrambled eggs 180, a slice of bread 35, a slice of pizza 110, \
    a slice of cheese 25, a biscuit 15, a bread roll or crumpet 60, a naan 90, a pat of butter 10, a splash of milk in tea or coffee 30, \
    a piece of fruit 130, a burger 220, a main dish such as a curry 350, a side dish or vegetables 100, fries 115, \
    a bag of crisps 30, a handful 30, a teaspoon 5, a tablespoon 15, a cup 200, a mug or glass 250, a bowl or plate 300
    """)
    let gramsEach: Double

    static let units = [
        "whole", "piece", "slice", "small", "medium", "large", "cup", "mug", "tablespoon", "teaspoon", "splash", "pat", "handful",
        "glass", "pint", "can", "bottle", "bag", "bar", "bowl", "plate", "serving", "scoop", "g", "ml", "oz"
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
        let solids = protein + carbs + fat + alcohol
        guard solids <= 100 else { return [:] }
        // What is not water has to fit beside it, though the water can be wrong too.
        let scale = solids > 0 ? max(0.5, min(1, (100 - water) / solids)) : 1
        let calories = 4 * protein + 4 * carbs + 9 * fat + 7 * alcohol
        return [.calories: calories, .protein: protein, .carbs: carbs, .fat: fat].mapValues { $0 * scale }
    }
}

@available(iOS 26.0, *)
@Generable
struct ReadSubject {
    @Guide(description: "What the picture shows, in a few words. The name of the dish when it has one")
    let subject: String
    @Guide(description: "Whether any food or drink can be seen. False for an empty plate or a picture of something else")
    let showsFood: Bool
    @Guide(description: "True if this is a shop shelf, supermarket aisle, or display of many packaged products rather than a meal or single item")
    let isShopDisplay: Bool
    @Guide(description: "Whether the picture is sharp enough to recognise what is in it. False for a blurred picture")
    let isSharp: Bool
}

@available(iOS 26.0, *)
@Generable
struct ReadPicture {
    @Guide(description: "Each food and drink in the picture", .maximumCount(15))
    let foods: [ReadPictureFood]

    var mention: MealMention { MealMention(foods: foods.compactMap(\.mention)) }
}

@available(iOS 26.0, *)
@Generable
struct ReadPictureFood {
    @Guide(description: "The food or dish, without numbers, sizes or units")
    let name: String
    @Guide(description: "How many of the unit can be seen, such as 2 for two sausages")
    let quantity: Double
    @Guide(description: "What the quantity counts. whole when foods are only counted", .anyOf(ReadFood.units))
    let unit: String
    @Guide(description: """
    The typical weight in grams of one unit. An egg is 50, a sausage 60, a rasher of bacon 25, a slice of bread 35, half a tomato 50, a biscuit 15, \
    a piece of sushi 30, a piece of fruit 130, a burger 220, a main dish such as a curry or pasta with its sauce 350, a piece of meat or fish 150, \
    cooked rice 180, a side dish or vegetables 100, chips 150, a bag of crisps 30, grated cheese 15, a cup of coffee 200, a glass 250
    """)
    let gramsEach: Double

    var mention: FoodMention? { ReadFood(name: name, quantity: quantity, unit: unit, gramsEach: gramsEach).mention }
}

struct IngredientEstimate: Equatable, Sendable {
    let name: String
    let grams: Double
}

@available(iOS 26.0, *)
@Generable
struct ReadIngredients {
    @Guide(description: "Main everyday ingredients that make up one serving of the dish", .maximumCount(5))
    let ingredients: [ReadIngredient]

    var items: [IngredientEstimate] {
        ingredients.compactMap { item in
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, item.grams > 0, item.grams <= 2000 else { return nil }
            return IngredientEstimate(name: name, grams: item.grams)
        }
    }
}

@available(iOS 26.0, *)
@Generable
struct ReadIngredient {
    @Guide(description: "Plain everyday ingredient name, such as chicken breast, white rice, olive oil")
    let name: String
    @Guide(description: "Approximate weight in grams for one serving", .range(5...800))
    let grams: Double
}
