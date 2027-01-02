import Foundation

/// What a person has logged before, for suggesting foods and finding them again.
struct FoodHistory {
    private struct Food {
        let words: String
        /// The latest version logged.
        let value: FoodValue
        var days: [Meal: Set<String>] = [:]
    }

    private var foods: [Food] = []
    private var meals: [String: [Meal: [FoodValue]]] = [:]

    init() {}

    init(_ days: [String: NutritionDay]) {
        var places: [String: Int] = [:]
        for date in days.keys.sorted(by: >) {
            for value in (days[date]?.food ?? []).reversed().compactMap(\.value) {
                if let meal = value.meal { meals[date, default: [:]][meal, default: []].append(value) }
                guard let name = value.name else { continue }
                let key = name.lowercased()
                let place = places[key] ?? foods.count
                if place == foods.count {
                    places[key] = place
                    foods.append(Food(words: Self.plain(name), value: value))
                }
                if let meal = value.meal { foods[place].days[meal, default: []].insert(date) }
            }
        }
    }

    private static func plain(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// Foods logged most often for a meal in the past two months, then other recent foods.
    func usual(for meal: Meal, before date: String, limit: Int = 8) -> [FoodValue] {
        let start = JournalDay.shift(date, by: -60)
        let counts = foods.map { food in food.days[meal]?.count { $0 >= start && $0 <= date } ?? 0 }
        return foods.indices
            .sorted { counts[$0] == counts[$1] ? $0 < $1 : counts[$0] > counts[$1] }
            .prefix(limit)
            .map { foods[$0].value }
    }

    /// The foods of a meal on the day before `date`, in the order they were eaten.
    func dayBefore(_ date: String, meal: Meal) -> [FoodValue] {
        (meals[JournalDay.previous(date)]?[meal] ?? []).reversed()
    }

    /// The time of day a meal is usually logged, in minutes after midnight.
    func usualMinute(for meal: Meal, before date: String, timezone: String) -> Int {
        let calendar = NutritionTime.calendar(timezone)
        let minutes = meals.keys.filter { $0 < date }.sorted(by: >)
            .compactMap { meals[$0]?[meal]?.last }
            .prefix(14)
            .map { value in
                let parts = calendar.dateComponents([.hour, .minute], from: JournalCoding.instant(value.loggedAt))
                return (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            }
            .sorted()
        return minutes.isEmpty ? meal.typicalMinute : minutes[minutes.count / 2]
    }

    /// Foods whose names have every word typed, newest first.
    func matching(_ query: String) -> [FoodValue] {
        let words = Self.plain(query).split(whereSeparator: \.isWhitespace)
        return foods.filter { food in words.allSatisfy { food.words.contains($0) } }.map(\.value)
    }

    func exactMatch(for query: String) -> [FoodValue] {
        let target = FoodRanking.words(query)
        guard !target.isEmpty else { return [] }
        return foods.compactMap { food -> FoodValue? in
            guard !food.value.isEstimate, food.value.caloriesKcal != nil else { return nil }
            guard let name = food.value.name, FoodRanking.words(name) == target else { return nil }
            return food.value
        }
    }
}

extension Meal {
    var typicalMinute: Int {
        switch self {
        case .breakfast: 8 * 60
        case .lunch: 12 * 60 + 30
        case .dinner: 19 * 60
        case .snack: 16 * 60
        }
    }

    /// The name inside a sentence, such as "Add to lunch".
    var phrase: String { title.lowercased() }
}

/// The meal and time that foods are being logged to. Each follows the other until it is chosen by hand.
struct LogMoment {
    private(set) var date: String
    let today: String
    let timezone: String
    private(set) var meal: Meal
    private var time: Date?
    private var hasChosenMeal = false
    private var hasChosenTime = false

    init(date: String, today: String, timezone: String, now: Date = Date()) {
        self.date = date
        self.today = today
        self.timezone = timezone
        meal = Self.usualMeal(at: now, timezone: timezone)
    }

    /// When something was already logged, and the meal it was logged to.
    init(of value: FoodValue, today: String, timezone: String) {
        let instant = JournalCoding.instant(value.loggedAt)
        date = JournalCoding.day(instant, timezone: timezone)
        self.today = today
        self.timezone = timezone
        meal = value.meal ?? Self.usualMeal(at: instant, timezone: timezone)
        time = instant
        hasChosenMeal = true
        hasChosenTime = true
    }

    var isToday: Bool { date == today }

    /// The time to log at: now, unless another was picked. It stays on `date` when the page is open past midnight.
    func instant(now: Date = Date()) -> Date {
        time ?? (isToday ? range(now: now).upperBound : NutritionTime.sameTime(as: now, on: date, timezone: timezone))
    }

    /// The times that can be picked, which never include the future.
    func range(now: Date = Date()) -> ClosedRange<Date> {
        let calendar = NutritionTime.calendar(timezone)
        let start = calendar.startOfDay(for: NutritionTime.sameTime(as: now, on: date, timezone: timezone))
        let end = calendar.date(byAdding: DateComponents(day: 1, minute: -1), to: start) ?? start
        return start...(isToday ? max(start, min(now, end)) : end)
    }

    mutating func choose(_ meal: Meal, usualMinute: Int, now: Date = Date()) {
        self.meal = meal
        hasChosenMeal = true
        guard !hasChosenTime else { return }
        if isToday, meal == Self.usualMeal(at: now, timezone: timezone) {
            time = nil
            return
        }
        let range = range(now: now)
        let usual = NutritionTime.calendar(timezone).date(
            bySettingHour: usualMinute / 60, minute: usualMinute % 60, second: 0, of: range.lowerBound
        )
        time = usual.flatMap { range.contains($0) ? $0 : nil }
    }

    mutating func choose(_ time: Date, now: Date = Date()) {
        let range = range(now: now)
        self.time = min(max(time, range.lowerBound), range.upperBound)
        hasChosenTime = true
        followTime(now: now)
    }

    /// Moves to the day of `instant` as well.
    mutating func move(to instant: Date, now: Date = Date()) {
        date = min(JournalCoding.day(instant, timezone: timezone), today)
        choose(instant, now: now)
    }

    /// Changes only the meal, for food whose time is already known.
    mutating func keepTime(for meal: Meal) { self.meal = meal }

    mutating func chooseNow(_ now: Date = Date()) {
        time = nil
        hasChosenTime = true
        followTime(now: now)
    }

    private mutating func followTime(now: Date) {
        if !hasChosenMeal { meal = Self.usualMeal(at: instant(now: now), timezone: timezone) }
    }

    private static func usualMeal(at time: Date, timezone: String) -> Meal {
        .usual(atHour: NutritionTime.calendar(timezone).component(.hour, from: time))
    }
}
