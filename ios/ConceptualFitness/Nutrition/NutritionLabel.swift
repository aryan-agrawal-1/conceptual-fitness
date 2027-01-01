import CoreGraphics
import Foundation

/// A printed word and where it is, with y growing downwards and lines of text level.
struct LabelWord {
    let text: String
    let box: CGRect
}

/// The amounts read from a printed nutrition table. Anything that was not read is missing, never zero.
struct NutritionLabel: Hashable {
    var amounts: [Nutrient: Double]
    /// The weight the amounts are for, or nil when the label did not say.
    var weight: Double?
    /// The weight of one serving, when the label lists it.
    var serving: Double?
    var unit: String
    /// False on labels that list sodium itself, as in the US.
    var listsSalt: Bool

    /// Nil when there is too little to be a nutrition table.
    init?(_ words: [LabelWord]) {
        let rows = LabelRow.rows(of: words)
        let per100 = rows.lazy.compactMap(\.per100).first
        let firstNutrient = rows.firstIndex { $0.nutrients.contains { $0.key != nil && !$0.amounts.isEmpty } } ?? 0
        let weights = rows.enumerated().flatMap { index, row in
            index < firstNutrient || row.mentionsServing ? row.weights : []
        }.filter { $0.value != 100 && (1...1000).contains($0.value) }

        unit = per100?.unit ?? weights.first?.unit ?? "g"
        serving = weights.first?.value
        weight = per100 == nil ? serving : 100
        listsSalt = rows.contains(where: \.listsSalt) || !rows.flatMap(\.nutrients).contains { $0.key == .sodium && !$0.amounts.isEmpty }
        amounts = [:]
        // Some tables repeat a word, such as "fat" in a claim on the front, so the first row with an amount counts.
        for nutrient in rows.flatMap(\.nutrients) {
            guard let key = nutrient.key, amounts[key] == nil else { continue }
            amounts[key] = Self.pick(nutrient.amounts, under: per100?.x)
        }
        if amounts[.calories] == nil {
            amounts[.calories] = Self.pick(rows.flatMap(\.kilojoules), under: per100?.x).map { ($0 / 4.184).rounded() }
        }
        let most = weight ?? 1000
        amounts = amounts.filter { nutrient, amount in
            switch nutrient {
            case .calories: amount <= most * 9
            case .sodium: amount <= most * 400
            default: amount <= most
            }
        }
        guard amounts.count >= 2, amounts.keys.contains(where: { $0 == .calories || Nutrient.macros.contains($0) }) else { return nil }
    }

    /// The amount in the column for 100 g, or in the first column.
    private static func pick(_ amounts: [LabelRow.Amount], under x: CGFloat?) -> Double? {
        guard let x else { return amounts.first?.value }
        return amounts.min { abs($0.x - x) < abs($1.x - x) }?.value
    }

    /// True when the calories are far from what the protein, carbs, fat and fibre add up to, so something was probably misread.
    static func looksWrong(_ amounts: [Nutrient: Double], weight: Double) -> Bool {
        guard let calories = amounts[.calories], let protein = amounts[.protein], let carbs = amounts[.carbs],
              let fat = amounts[.fat] else { return false }
        let expected = 4 * (protein + carbs) + 9 * fat + 2 * (amounts[.fiber] ?? 0)
        return abs(calories - expected) > max(weight / 5, calories / 5)
    }
}

/// One printed line, with its amounts sorted by the nutrient named before them.
private struct LabelRow {
    struct Amount {
        let value: Double
        let x: CGFloat
    }

    struct Weight {
        let value: Double
        let unit: String
        let x: CGFloat
    }

    struct Named {
        /// Nil for something the app does not keep, such as saturated fat.
        let key: Nutrient?
        var amounts: [Amount] = []
    }

    private(set) var nutrients: [Named] = []
    private(set) var kilojoules: [Amount] = []
    private(set) var weights: [Weight] = []
    private(set) var listsSalt = false
    let mentionsServing: Bool

    var per100: Weight? { weights.first { $0.value == 100 } }

    /// Joins words into lines from left to right, each next to the closest word before it, because packets curve.
    static func rows(of words: [LabelWord]) -> [LabelRow] {
        var lines: [[LabelWord]] = []
        for word in words.sorted(by: { $0.box.minX < $1.box.minX }) {
            func distance(_ line: [LabelWord]) -> CGFloat {
                guard let last = line.last else { return .infinity }
                return abs(last.box.midY - word.box.midY) / max(last.box.height, word.box.height)
            }
            if let index = lines.indices.min(by: { distance(lines[$0]) < distance(lines[$1]) }), distance(lines[index]) < 0.5 {
                lines[index].append(word)
            } else {
                lines.append([word])
            }
        }
        return lines.sorted { $0[0].box.midY < $1[0].box.midY }.map(LabelRow.init)
    }

    private init(_ words: [LabelWord]) {
        var text = "", centers: [CGFloat] = []
        for word in words {
            let plain = Self.plain(word.text)
            for index in 0..<plain.count {
                centers.append(word.box.minX + word.box.width * (CGFloat(index) + 0.5) / CGFloat(max(plain.count, 1)))
            }
            centers.append(word.box.maxX)
            text += plain + " "
        }
        func x(_ range: Range<String.Index>) -> CGFloat {
            let start = text.distance(from: text.startIndex, to: range.lowerBound)
            return centers[start + text.distance(from: range.lowerBound, to: range.upperBound) / 2]
        }

        mentionsServing = text.contains(/serving|portion/)
        for match in text.matches(of: /(\d+(?:\.\d+)?) ?(g|ml|9)\b/) {
            // A "g" is often read as a 9, which only "100g" gives away.
            guard match.2 != "9" || match.0 == "1009", let value = Double(match.1) else { continue }
            weights.append(Weight(value: value, unit: match.2 == "ml" ? "ml" : "g", x: x(match.1.startIndex..<match.1.endIndex)))
        }

        let names = text.matches(of: Self.names)
        for (index, name) in names.enumerated() {
            let end = index + 1 < names.count ? names[index + 1].range.lowerBound : text.endIndex
            let part = text[name.range.upperBound..<end]
            let key = Self.key(String(name.0))
            guard key != .calories else {
                nutrients.append(Named(key: .calories, amounts: Self.calories(in: part, x: x)))
                continue
            }
            let isSalt = name.0 == "salt"
            let isMilligrams = part.contains(/\(mg\)/) || (name.0 == "sodium" && !part.contains(/\d ?g/))
            let amounts: [Amount] = part.matches(of: Self.amount).compactMap { match in
                guard var value = Double(match.1), !["%", "kcal", "cal", "kj", "ml"].contains(match.2 ?? "") else { return nil }
                if match.2 == nil, !isMilligrams, let shorter = Self.withoutMisreadUnit(String(match.1)) { value = shorter }
                let isMg = match.2 == "mg" || (match.2 == nil && isMilligrams)
                if key == .sodium {
                    value *= (isMg ? 1 : 1000) * (isSalt ? 0.4 : 1)
                } else if isMg {
                    value /= 1000
                }
                return Amount(value: (value * 1000).rounded() / 1000, x: x(match.1.startIndex..<match.1.endIndex))
            }
            nutrients.append(Named(key: key, amounts: amounts))
            if isSalt, !amounts.isEmpty { listsSalt = true }
        }
        // Calories are often on a line of their own, under the kilojoules.
        if !nutrients.contains(where: { $0.key == .calories }) {
            nutrients.append(Named(key: .calories, amounts: Self.calories(in: text[...], x: x)))
        }
        kilojoules = text.matches(of: /(\d+(?:\.\d+)?) ?kj/).compactMap { match in
            Double(match.1).map { Amount(value: $0, x: x(match.1.startIndex..<match.1.endIndex)) }
        }
    }

    private static let amount = /(\d+(?:\.\d+)?) ?(kcal|cal|kj|mg|ml|g|%)?/
    private static let names = /energy|calories|(?:saturate[sd]?|trans|monounsaturate[sd]?|polyunsaturate[sd]?|added)(?: fat| sugars?)?|fat\b|carbohydrates?|sugars?\b|polyols|starch|fibre|fiber|protein|salt\b|sodium/

    private static func key(_ name: String) -> Nutrient? {
        switch name {
        case "energy", "calories": .calories
        case "fat": .fat
        case "carbohydrate", "carbohydrates": .carbs
        case "sugar", "sugars": .sugar
        case "fibre", "fiber": .fiber
        case "protein": .protein
        case "salt", "sodium": .sodium
        default: nil
        }
    }

    private static func calories(in part: Substring, x: (Range<String.Index>) -> CGFloat) -> [Amount] {
        let all = part.matches(of: amount).compactMap { match in
            Double(match.1).map { (value: $0, unit: match.2, x: x(match.1.startIndex..<match.1.endIndex)) }
        }
        let marked = all.filter { $0.unit == "kcal" || $0.unit == "cal" }
        if !marked.isEmpty { return marked.map { Amount(value: $0.value, x: $0.x) } }
        let bare = all.filter { $0.unit == nil }
        guard part.contains("kj") else {
            // A US label names calories without a unit, and a table can name the unit once for the whole line.
            return part.contains("kcal") || part.startIndex != part.base.startIndex ? bare.map { Amount(value: $0.value, x: $0.x) } : []
        }
        // "Energy (kJ/kcal) 1531/362" lists both without units, in either order.
        return zip(bare, bare.dropFirst()).compactMap { first, second in
            let (low, high) = first.value < second.value ? (first, second) : (second, first)
            return low.value > 0 && (3.8...4.6).contains(high.value / low.value) ? Amount(value: low.value, x: low.x) : nil
        }
    }

    /// "12.0g" is often read as "12.09".
    private static func withoutMisreadUnit(_ number: String) -> Double? {
        guard number.count > 1, number.hasSuffix("9") else { return nil }
        return number.contains(/\.\d9$/) || Double(number).map({ $0 > 100 }) == true ? Double(number.dropLast()) : nil
    }

    /// Lowercase without accents, with decimal points and the letters that are often mistaken for digits put right.
    private static func plain(_ word: String) -> String {
        word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacing(/(\d),(\d)/) { "\($0.1).\($0.2)" }
            .replacing(/\bo(\.\d)/) { "0\($0.1)" }
            .replacing(/(\d\.)o/) { "\($0.1)0" }
            .replacing(/(\d)q\b/) { "\($0.1)g" }
    }
}
