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
        guard !words.isEmpty else { return nil }
        let all = LabelRow.rows(of: words)
        let start = all.firstIndex(where: \.listsEnergy).flatMap { energy in all[...energy].lastIndex { $0.per100 != nil } }
        let rows = all[(start ?? 0)...]
        let firstNutrient = rows.firstIndex { $0.nutrients.contains { $0.key != nil && !$0.amounts.isEmpty } } ?? 0
        let lastNutrient = rows.lastIndex { $0.nutrients.contains { $0.key != nil && !$0.amounts.isEmpty } } ?? all.count - 1
        let per100 = rows[...lastNutrient].lazy.compactMap(\.per100).first
        let weights = all.enumerated().flatMap { index, row in
            row.mentionsServing || (row.mentionsWeight && (firstNutrient - 3..<firstNutrient).contains(index)) ? row.weights : []
        }.filter { $0.value != 100 && (1...1000).contains($0.value) }

        unit = per100?.unit ?? weights.first?.unit ?? "g"
        serving = weights.first?.value
        listsSalt = rows.contains(where: \.listsSalt) || !rows.flatMap(\.nutrients).contains { $0.key == .sodium && !$0.amounts.isEmpty }
        // Some tables repeat a word, such as "fat" in a claim on the front, so the first row with an amount counts.
        var printed: [Nutrient: [LabelRow.Amount]] = [:]
        var calories: [[LabelRow.Amount]] = []
        for nutrient in rows.flatMap(\.nutrients) where !nutrient.amounts.isEmpty {
            if nutrient.key == .calories { calories.append(nutrient.amounts) }
            if let key = nutrient.key, printed[key] == nil { printed[key] = nutrient.amounts }
        }
        let kilojoules = rows.lazy.map(\.kilojoules).first { !$0.isEmpty } ?? []
        // Only a weight beside "per 100g" heads a column. One in a sentence can be anywhere.
        let header = all.firstIndex { $0.per100 != nil && $0.per100?.x == per100?.x }
        let servingColumn = header.flatMap { index in
            all[max(index - 1, 0)...min(index + 1, all.count - 1)].lazy.flatMap(\.weights).first { $0.value == weights.first?.value }
        }
        let columns = LabelColumns(
            Array(printed.values) + [kilojoules], under: per100?.x, serving: serving, at: servingColumn?.x,
            edge: words.map(\.box.minX).min() ?? 0
        )
        weight = switch columns.basis {
        case .hundred: 100
        case .serving: serving
        case .unknown: nil
        }
        printed[.calories] = calories.first { columns.amount($0) != nil }
        amounts = printed.compactMapValues(columns.amount)
        if let energy = columns.amount(kilojoules) {
            let converted = (energy / 4.184).rounded()
            if let calories = amounts[.calories] {
                if !(3.8...4.6).contains(energy / max(calories, 1)), abs(calories - converted) > 2 { amounts[.calories] = nil }
            } else if calories.isEmpty {
                amounts[.calories] = converted
            }
        }
        removeLostDecimalPoints(printed, columns)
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

    /// Leaves out amounts that look ten times too big, such as 3.5 read as 35, going by the other column and the calories.
    private mutating func removeLostDecimalPoints(_ printed: [Nutrient: [LabelRow.Amount]], _ columns: LabelColumns) {
        if let calories = amounts[.calories], let other = printed[.calories].flatMap(columns.other), other > 0 {
            let scale = calories / other
            for (nutrient, amount) in amounts where nutrient != .calories {
                guard let expected = printed[nutrient].flatMap(columns.other).map({ $0 * scale }) else { continue }
                let rounding = scale * (nutrient == .sodium ? 40 : 1)
                if amount > expected * 3, amount - expected > rounding { amounts[nutrient] = nil }
            }
        }
        let weight = weight ?? 100
        if Self.looksWrong(amounts, weight: weight) {
            let suspects = [Nutrient.protein, .carbs, .fat, .fiber].filter { nutrient in
                guard let amount = amounts[nutrient], amount >= 10, amount == amount.rounded() else { return false }
                var corrected = amounts
                corrected[nutrient] = amount / 10
                return !Self.looksWrong(corrected, weight: weight)
            }
            for nutrient in suspects { amounts[nutrient] = nil }
        }
        if let sugar = amounts[.sugar], let carbs = amounts[.carbs], sugar > carbs { amounts[.sugar] = nil }
    }

    /// True when the calories are far from what the protein, carbs, fat and fibre add up to, so something was probably misread.
    static func looksWrong(_ amounts: [Nutrient: Double], weight: Double) -> Bool {
        guard let calories = amounts[.calories] else { return false }
        let carbs = amounts[.carbs] ?? amounts[.sugar] ?? 0
        let expected = 4 * ((amounts[.protein] ?? 0) + carbs) + 9 * (amounts[.fat] ?? 0) + 2 * (amounts[.fiber] ?? 0)
        let isMissingSome = Nutrient.macros.contains { amounts[$0] == nil }
        return (isMissingSome ? expected - calories : abs(calories - expected)) > max(weight / 5, calories / 5)
    }
}

/// Which printed column to read when a table also lists amounts per serving.
private struct LabelColumns {
    enum Basis {
        case hundred, serving, unknown
    }

    private(set) var basis: Basis
    private var isFirst = true
    private var main: CGFloat?
    private var second: CGFloat?
    private var serving: Double?

    init(_ lines: [[LabelRow.Amount]], under header: CGFloat?, serving: Double?, at servingHeader: CGFloat?, edge: CGFloat) {
        basis = header == nil ? .serving : .hundred
        if let (hundred, other) = Self.matched(lines, serving: serving) {
            basis = .hundred
            isFirst = hundred < other
            (main, second) = (hundred, other)
            self.serving = serving
            return
        }
        let pairs = lines.filter { $0.count == 2 }
        guard let first = Self.middle(lines.compactMap(\.first?.x)) else { return }
        if let header, let servingHeader, abs(first - servingHeader) < abs(first - header) {
            basis = .serving
            main = first
            return
        }
        guard let left = Self.middle(pairs.map(\.[0].x)), let right = Self.middle(pairs.map(\.[1].x)) else {
            main = header
            if let header, abs(first - header) > (header - edge) / 4 { basis = .unknown }
            return
        }
        if header == nil { basis = .unknown }
        isFirst = pairs.count { line in header.map { abs(line[0].x - $0) <= abs(line[1].x - $0) } ?? true } * 2 >= pairs.count
        (main, second) = isFirst ? (left, right) : (right, left)
    }

    private static func matched(_ lines: [[LabelRow.Amount]], serving: Double?) -> (hundred: CGFloat, serving: CGFloat)? {
        guard let serving, !(80...125).contains(serving) else { return nil }
        let lines = lines.map { $0.filter { $0.value > 0 } }.filter { $0.count > 1 }
        let matches = lines.compactMap { line in pair(in: line, serving: serving).map { (hundred: $0.hundred.x, serving: $0.serving.x) } }
        let isFirst = matches.count { $0.hundred < $0.serving } * 2 > matches.count
        let agreeing = matches.filter { ($0.hundred < $0.serving) == isFirst }
        guard agreeing.count >= 2, agreeing.count * 2 >= lines.count,
              let hundred = middle(agreeing.map(\.hundred)), let other = middle(agreeing.map(\.serving)) else { return nil }
        return (hundred, other)
    }

    private static func pair(in line: [LabelRow.Amount], serving: Double) -> (hundred: LabelRow.Amount, serving: LabelRow.Amount)? {
        let expected = log(100 / serving)
        return zip(line, line.dropFirst()).lazy.compactMap { left, right in
            guard left.value > 0, right.value > 0 else { return nil }
            let ratio = log(left.value / right.value), rounding = 0.03 + 0.05 / min(left.value, right.value)
            if abs(ratio - expected) < rounding { return (left, right) }
            return abs(ratio + expected) < rounding ? (right, left) : nil
        }.first
    }

    private static func middle(_ values: [CGFloat]) -> CGFloat? { values.isEmpty ? nil : values.sorted()[values.count / 2] }

    func amount(_ line: [LabelRow.Amount]) -> Double? {
        if let serving, let pair = Self.pair(in: line, serving: serving) { return pair.hundred.value }
        guard let main, let closest = line.min(by: { abs($0.x - main) < abs($1.x - main) }) else { return line.first?.value }
        let likely = line.count == 2 && second != nil ? line[isFirst ? 0 : 1] : closest
        if line.count != 2 || serving != nil, let second, abs(likely.x - second) < abs(likely.x - main) { return nil }
        return likely.value
    }

    func other(_ line: [LabelRow.Amount]) -> Double? { line.count == 2 && second != nil ? line[isFirst ? 1 : 0].value : nil }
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
    let mentionsWeight: Bool

    var listsEnergy: Bool { !kilojoules.isEmpty || nutrients.contains { $0.key == .calories && !$0.amounts.isEmpty } }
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
        mentionsWeight = text.contains(/\bper\b|\b100 ?(g|ml)|\(\d+(\.\d+)? ?(g|ml)\)/)
        for match in text.matches(of: /(\d+(?:\.\d+)?) ?(g|ml)\b/) {
            guard let value = Double(match.1) else { continue }
            weights.append(Weight(value: value, unit: String(match.2), x: x(match.1.startIndex..<match.1.endIndex)))
        }
        // A "g" is often read as a 9, which only "100g" gives away.
        for match in text.matches(of: /\b1009\b/) {
            weights.append(Weight(value: 100, unit: "g", x: x(match.range)))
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
                guard var value = Double(match.1), !part[..<match.range.lowerBound].hasSuffix("per "),
                      !["%", "kcal", "cal", "kj", "ml"].contains(match.2 ?? "") else { return nil }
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
            .replacing(/([1-9]),(\d{3})(?=kj|$)/) { "\($0.1)\($0.2)" }
            .replacing(/(\d),(\d)/) { "\($0.1).\($0.2)" }
            .replacing(/\bo(\.\d)/) { "0\($0.1)" }
            .replacing(/(\d\.)o/) { "\($0.1)0" }
            .replacing(/(\d)q\b/) { "\($0.1)g" }
    }
}
