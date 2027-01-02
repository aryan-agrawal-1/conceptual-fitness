import Foundation

enum Meal: String, Codable, CaseIterable, Identifiable {
    case breakfast, lunch, dinner, snack

    var id: String { rawValue }

    var title: String {
        switch self {
        case .breakfast: "Breakfast"
        case .lunch: "Lunch"
        case .dinner: "Dinner"
        case .snack: "Snacks"
        }
    }

    static func usual(atHour hour: Int) -> Meal {
        switch hour {
        case 4..<11: .breakfast
        case 11..<15: .lunch
        case 17..<22: .dinner
        default: .snack
        }
    }
}

enum Nutrient: CaseIterable, Identifiable {
    case calories, protein, carbs, fat, fiber, sugar, sodium

    static let macros: [Nutrient] = [.protein, .carbs, .fat]
    static let others: [Nutrient] = [.fiber, .sugar, .sodium]

    var id: Self { self }

    var title: String {
        switch self {
        case .calories: "Calories"
        case .protein: "Protein"
        case .carbs: "Carbs"
        case .fat: "Fat"
        case .fiber: "Fibre"
        case .sugar: "Sugar"
        case .sodium: "Sodium"
        }
    }

    var unit: String {
        switch self {
        case .calories: "kcal"
        case .sodium: "mg"
        default: "g"
        }
    }

    var spokenUnit: String {
        switch self {
        case .calories: "kilocalories"
        case .sodium: "milligrams"
        default: "grams"
        }
    }

    var amount: WritableKeyPath<FoodValue, Double?> { path() }

    func path<Amounts: NutrientAmounts>() -> WritableKeyPath<Amounts, Double?> {
        switch self {
        case .calories: \.caloriesKcal
        case .protein: \.proteinG
        case .carbs: \.carbsG
        case .fat: \.fatG
        case .fiber: \.fiberG
        case .sugar: \.sugarG
        case .sodium: \.sodiumMg
        }
    }

    /// Nil when the amount is unknown, which is never the same as zero.
    func text(_ value: Double?) -> String? {
        value.map { "\(number($0)) \(unit)" }
    }

    func number(_ value: Double) -> String {
        let isSmall = value < 10 && self != .calories && self != .sodium
        return value.formatted(.number.precision(.fractionLength(0...(isSmall ? 1 : 0))).grouping(.never))
    }
}

struct FoodValue: Codable, Hashable {
    var entryDate: String
    var loggedAt: String
    var origin = "manual"
    var name: String?
    var meal: Meal?
    var caloriesKcal: Double?
    var proteinG: Double?
    var carbsG: Double?
    var fatG: Double?
    var fiberG: Double?
    var sugarG: Double?
    var sodiumMg: Double?
    var sourceName: String?

    var displayName: String { name ?? "Food" }
    /// True when the model on a device guessed the amounts.
    var isEstimate: Bool { ["estimate", "photo"].contains(origin) }
}

struct WaterValue: Codable, Equatable {
    var entryDate: String
    var loggedAt: String
    var origin = "manual"
    var amountMl: Double
    var sourceName: String?
}

protocol NutritionValue: Codable, Equatable {
    var entryDate: String { get }
    var loggedAt: String { get }
    var origin: String { get }

    func applying(_ correction: FoodCorrection) -> Self
}

extension FoodValue: NutritionValue {}
extension WaterValue: NutritionValue {
    /// Imported water can only be left out.
    func applying(_ correction: FoodCorrection) -> WaterValue { self }
}

struct NutritionLog<Value: NutritionValue>: Codable, Identifiable, JournalEdit {
    let id: String
    var editedAt: String
    var mutationId: String
    var deleted = false
    /// The log that counts instead, when the same entry also arrived through another source.
    var copyOf: String?
    var value: Value?
    var correction: LogCorrection?

    var isImported: Bool { value?.origin == "imported" }
}

struct NutritionWrite<Value: NutritionValue>: Encodable {
    let id: String
    let editedAt: String
    let mutationId: String
    let deleted: Bool
    let value: Value?

    init(_ log: NutritionLog<Value>) {
        id = log.id
        editedAt = log.editedAt
        mutationId = log.mutationId
        deleted = log.deleted
        value = log.value
    }
}

struct CorrectionWrite: Encodable {
    let id: String
    let editedAt: String
    let mutationId: String
    let value: FoodCorrection?

    init?<Value>(_ log: NutritionLog<Value>?) {
        guard let log, let correction = log.correction else { return nil }
        id = log.id
        editedAt = correction.editedAt
        mutationId = correction.mutationId
        value = correction.value
    }
}

struct NutritionPush: Encodable {
    let food: [NutritionWrite<FoodValue>]
    let water: [NutritionWrite<WaterValue>]
    let goals: [NutritionGoal]
    let foodCorrections: [CorrectionWrite]
    let waterCorrections: [CorrectionWrite]

    private var corrections: [CorrectionWrite] { foodCorrections + waterCorrections }
    var isEmpty: Bool { food.isEmpty && water.isEmpty && goals.isEmpty && corrections.isEmpty }
    var ids: Set<String> { Set(food.map(\.id) + water.map(\.id) + goals.map(\.startDate) + corrections.map(\.id)) }
}

enum NutritionChange: Decodable {
    case food(NutritionLog<FoodValue>)
    case water(NutritionLog<WaterValue>)
    case goal(NutritionGoal)

    private enum CodingKeys: String, CodingKey { case kind }

    init(from decoder: Decoder) throws {
        let kind = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .kind)
        self = switch kind {
        case "water": .water(try NutritionLog(from: decoder))
        case "goal": .goal(try NutritionGoal(from: decoder))
        default: .food(try NutritionLog(from: decoder))
        }
    }
}

struct NutritionPage: Decodable {
    let changes: [NutritionChange]
    let cursor: Int
    let hasMore: Bool
}

struct NutritionReceipt: Decodable {
    let acknowledgements: [NutritionChange]
}

struct NutritionSnapshot: Codable {
    var food: [String: NutritionLog<FoodValue>] = [:]
    var water: [String: NutritionLog<WaterValue>] = [:]
    /// By the day each one starts.
    var goals: [String: NutritionGoal] = [:]
    /// Calories burned by day. Today is an estimate for the whole day.
    var burned: [String: Double] = [:]
    /// The ids of logs and the start dates of goals.
    var unsent: Set<String> = []
    /// The ids of imported logs whose corrections are unsent.
    var unsentCorrections: Set<String> = []
    var cursor = 0
    var hasSynced = false

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        food = try container.decode([String: NutritionLog<FoodValue>].self, forKey: .food)
        water = try container.decode([String: NutritionLog<WaterValue>].self, forKey: .water)
        // Files saved before goals existed have neither of these.
        goals = try container.decodeIfPresent([String: NutritionGoal].self, forKey: .goals) ?? [:]
        burned = try container.decodeIfPresent([String: Double].self, forKey: .burned) ?? [:]
        unsent = try container.decode(Set<String>.self, forKey: .unsent)
        unsentCorrections = try container.decodeIfPresent(Set<String>.self, forKey: .unsentCorrections) ?? []
        cursor = try container.decode(Int.self, forKey: .cursor)
        hasSynced = try container.decode(Bool.self, forKey: .hasSynced)
    }

    /// The goals that were set on or before a date.
    func goals(on date: String) -> GoalValue {
        goals.keys.filter { $0 <= date }.max().flatMap { goals[$0]?.value } ?? GoalValue()
    }

    mutating func setGoals(_ value: GoalValue, from date: String) {
        goals[date] = NutritionGoal(
            startDate: date, editedAt: JournalCoding.stamp(after: goals[date]?.editedAt),
            mutationId: UUID().uuidString.lowercased(), value: value
        )
        unsent.insert(date)
    }

    mutating func edit<Value>(
        _ logs: WritableKeyPath<NutritionSnapshot, [String: NutritionLog<Value>]>, id: String, value: Value?
    ) {
        self[keyPath: logs][id] = NutritionLog(
            id: id, editedAt: JournalCoding.stamp(after: self[keyPath: logs][id]?.editedAt),
            mutationId: UUID().uuidString.lowercased(), deleted: value == nil, value: value
        )
        unsent.insert(id)
    }

    mutating func correct<Value>(
        _ logs: WritableKeyPath<NutritionSnapshot, [String: NutritionLog<Value>]>, id: String,
        _ change: (inout FoodCorrection) -> Void
    ) {
        guard let log = self[keyPath: logs][id], log.isImported else { return }
        var value = log.correction?.value ?? FoodCorrection()
        change(&value)
        self[keyPath: logs][id]?.correction = LogCorrection(
            editedAt: JournalCoding.stamp(after: log.correction?.editedAt),
            mutationId: UUID().uuidString.lowercased(), value: value == FoodCorrection() ? nil : value
        )
        unsentCorrections.insert(id)
    }

    mutating func merge(_ changes: [NutritionChange]) {
        for change in changes {
            switch change {
            case .food(let log): merge(log, into: \.food)
            case .water(let log): merge(log, into: \.water)
            case .goal(let goal): merge(goal)
            }
        }
    }

    private mutating func merge(_ remote: NutritionGoal) {
        if unsent.contains(remote.startDate), let local = goals[remote.startDate] {
            guard remote.supersedes(local) else { return }
            unsent.remove(remote.startDate)
        }
        goals[remote.startDate] = remote
    }

    private mutating func merge<Value>(
        _ remote: NutritionLog<Value>, into logs: WritableKeyPath<NutritionSnapshot, [String: NutritionLog<Value>]>
    ) {
        if unsent.contains(remote.id), let local = self[keyPath: logs][remote.id] {
            guard remote.supersedes(local) else { return }
            unsent.remove(remote.id)
        }
        var log = remote
        if unsentCorrections.contains(remote.id), let local = self[keyPath: logs][remote.id]?.correction {
            if remote.deleted || remote.correction?.supersedes(local) == true {
                unsentCorrections.remove(remote.id)
            } else {
                log.correction = local
            }
        }
        self[keyPath: logs][remote.id] = remote.deleted ? nil : log
    }

    func nextPush(limit: Int = 100) -> NutritionPush {
        NutritionPush(
            food: unsent.compactMap { food[$0] }.prefix(limit).map(NutritionWrite.init),
            water: unsent.compactMap { water[$0] }.prefix(limit).map(NutritionWrite.init),
            goals: Array(unsent.compactMap { goals[$0] }.prefix(limit)),
            foodCorrections: Array(unsentCorrections.compactMap { CorrectionWrite(food[$0]) }.prefix(limit)),
            waterCorrections: Array(unsentCorrections.compactMap { CorrectionWrite(water[$0]) }.prefix(limit))
        )
    }

    /// Moves unsent changes dated after `now` back to it, and says if there were any.
    mutating func redate(_ ids: Set<String>, laterThan now: Date) -> Bool {
        let stamp = JournalCoding.timestamp(now)
        var hasChanged = false
        for id in ids.intersection(unsent) {
            if let log = food[id], JournalCoding.instant(log.editedAt) > now {
                food[id]?.editedAt = stamp
                hasChanged = true
            }
            if let log = water[id], JournalCoding.instant(log.editedAt) > now {
                water[id]?.editedAt = stamp
                hasChanged = true
            }
            if let goal = goals[id], JournalCoding.instant(goal.editedAt) > now {
                goals[id]?.editedAt = stamp
                hasChanged = true
            }
        }
        for id in ids.intersection(unsentCorrections) {
            if let correction = food[id]?.correction, JournalCoding.instant(correction.editedAt) > now {
                food[id]?.correction?.editedAt = stamp
                hasChanged = true
            }
            if let correction = water[id]?.correction, JournalCoding.instant(correction.editedAt) > now {
                water[id]?.correction?.editedAt = stamp
                hasChanged = true
            }
        }
        return hasChanged
    }
}

enum NutritionEntry: Identifiable {
    case food(NutritionLog<FoodValue>)
    case water(NutritionLog<WaterValue>)

    var id: String {
        switch self {
        case .food(let log): log.id
        case .water(let log): log.id
        }
    }

    var loggedAt: String {
        switch self {
        case .food(let log): log.value?.loggedAt ?? log.editedAt
        case .water(let log): log.value?.loggedAt ?? log.editedAt
        }
    }

    var isLeftOut: Bool {
        switch self {
        case .food(let log): log.isLeftOut
        case .water(let log): log.isLeftOut
        }
    }
}

struct NutritionDay {
    var food: [NutritionLog<FoodValue>] = []
    var water: [NutritionLog<WaterValue>] = []
    /// Imported logs the person chose not to count. They stay listed so that they can be counted again.
    var leftOutFood: [NutritionLog<FoodValue>] = []
    var leftOutWater: [NutritionLog<WaterValue>] = []
    /// The closest likely duplicate of a food, by id.
    var duplicates: [String: String] = [:]

    var isEmpty: Bool { food.isEmpty && water.isEmpty }

    var waterMl: Double? {
        water.isEmpty ? nil : water.reduce(0) { $0 + ($1.value?.amountMl ?? 0) }
    }

    /// Food and water together, newest first, including what is left out.
    var entries: [NutritionEntry] {
        let all: [NutritionEntry] = (food + leftOutFood).map { .food($0) } + (water + leftOutWater).map { .water($0) }
        let timed: [(entry: NutritionEntry, time: Date)] = all.map { ($0, JournalCoding.instant($0.loggedAt)) }
        return timed
            .sorted { $0.time == $1.time ? $0.entry.id < $1.entry.id : $0.time > $1.time }
            .map { $0.entry }
    }

    func total(_ nutrient: Nutrient) -> Double? {
        let known = food.compactMap { $0.value?[keyPath: nutrient.amount] }
        return known.isEmpty ? nil : known.reduce(0, +)
    }

    /// True when some foods lack an amount that others have, so a total is lower than what was eaten.
    var hasPartialTotals: Bool {
        ([.calories] + Nutrient.macros).contains { nutrient in
            let known = food.count(where: { $0.value?[keyPath: nutrient.amount] != nil })
            return known > 0 && known < food.count
        }
    }

    static func byDate(_ snapshot: NutritionSnapshot) -> [String: NutritionDay] {
        var days: [String: NutritionDay] = [:]
        for (log, value) in listed(snapshot.food) {
            let list = log.isLeftOut ? \NutritionDay.leftOutFood : \NutritionDay.food
            days[value.entryDate, default: NutritionDay()][keyPath: list].append(log)
        }
        for (log, value) in listed(snapshot.water) {
            let list = log.isLeftOut ? \NutritionDay.leftOutWater : \NutritionDay.water
            days[value.entryDate, default: NutritionDay()][keyPath: list].append(log)
        }
        return days.mapValues { day in
            var day = day
            day.duplicates = FoodDuplicates.find(in: day.food)
            return day
        }
    }

    private static func listed<Value>(
        _ logs: [String: NutritionLog<Value>]
    ) -> [(NutritionLog<Value>, Value)] {
        let timed: [(NutritionLog<Value>, Value, Date)] = logs.values.compactMap { raw in
            let log = raw.corrected
            guard !log.deleted, log.copyOf == nil, let value = log.value else { return nil }
            return (log, value, JournalCoding.instant(value.loggedAt))
        }
        return timed
            .sorted { $0.2 == $1.2 ? $0.0.id < $1.0.id : $0.2 < $1.2 }
            .map { ($0.0, $0.1) }
    }
}

extension ProfileUnits {
    var volumeSymbol: String { self == .metric ? "ml" : "fl oz" }
    var volumeName: String { self == .metric ? "millilitres" : "fluid ounces" }
    /// A glass and a bottle, in millilitres.
    var quickVolumes: [Double] { self == .metric ? [250, 500] : [milliliters(8), milliliters(16)] }
    func volume(_ milliliters: Double) -> Double { self == .metric ? milliliters : milliliters / 29.5735295625 }
    func milliliters(_ value: Double) -> Double { self == .metric ? value : value * 29.5735295625 }

    func volumeNumber(_ milliliters: Double) -> String {
        volume(milliliters).formatted(.number.precision(.fractionLength(0)).grouping(.never))
    }

    func volumeText(_ milliliters: Double) -> String {
        "\(volumeNumber(milliliters)) \(volumeSymbol)"
    }
}
