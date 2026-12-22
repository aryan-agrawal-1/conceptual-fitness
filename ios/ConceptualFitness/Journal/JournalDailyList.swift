import Foundation
import os

struct JournalDailySections {
    struct Section: Identifiable {
        let id: String
        let title: String
        let behaviours: [JournalBehaviourData]
    }

    var pinned: [JournalBehaviourData] = []
    var privatePinned: [Section] = []
    var others: [JournalBehaviourData] = []
    var turnedOff: [JournalBehaviourData] = []
}

enum JournalDailyList {
    static let defaultPins = ["mood", "stress", "energy", "worked_late", "screen_in_bed"]
    static let dailyTarget = 5

    static func reachedTarget(_ logged: Int) -> Bool { logged >= dailyTarget }

    static let goalRules: [(words: [String], behaviours: Set<String>)] = [
        (["sleep", "circadian", "rest"], ["screen_in_bed", "worked_late", "night_shift", "sleep_mask", "caffeine"]),
        (["strength", "muscle", "exercise", "fitness", "recovery", "endurance"], ["energy", "muscle_soreness", "sauna", "stress"]),
        (["stress", "mental", "wellbeing", "well-being", "mood"], ["mood", "stress", "energy", "worked_late"]),
        (["weight", "nutrition", "health"], ["energy", "mood", "alcohol", "stress"])
    ]

    static func isPrivate(_ behaviour: JournalBehaviourData, in snapshot: JournalSnapshot) -> Bool {
        snapshot.catalogue?.categories.first { $0.id == behaviour.categoryId }?.requiresOptIn == true
    }

    static func isPinned(_ behaviour: JournalBehaviourData, in snapshot: JournalSnapshot) -> Bool {
        isPinned(behaviour, isPrivate: isPrivate(behaviour, in: snapshot), choices: choices(in: snapshot))
    }

    private static func choices(in snapshot: JournalSnapshot) -> [String: Bool] {
        Dictionary(snapshot.preferences.map { ($0.key, $0.value) }) { first, _ in first }
    }

    private static func isPinned(_ behaviour: JournalBehaviourData, isPrivate: Bool, choices: [String: Bool]) -> Bool {
        if isPrivate && choices["opt_in:\(behaviour.categoryId)"] != true { return false }
        return choices["pin:\(behaviour.id)"] ?? (isPrivate || defaultPins.contains(behaviour.id))
    }

    static func sections(_ snapshot: JournalSnapshot, day: String) -> JournalDailySections {
        guard let catalogue = snapshot.catalogue else { return JournalDailySections() }
        let privateCategories = catalogue.categories.filter(\.requiresOptIn)
        let privateIds = Set(privateCategories.map(\.id))
        let choices = choices(in: snapshot)
        let pinned = catalogue.behaviours.filter {
            isPinned($0, isPrivate: privateIds.contains($0.categoryId), choices: choices)
        }
        let pinnedIds = Set(pinned.map(\.id))

        var result = JournalDailySections()
        let standard = pinned.filter { !privateIds.contains($0.categoryId) }
        result.pinned = standard.sorted { order($0.id) == order($1.id) ? $0.id < $1.id : order($0.id) < order($1.id) }
        result.privatePinned = privateCategories.compactMap { category in
            let rows = pinned.filter { $0.categoryId == category.id }
            return rows.isEmpty ? nil : .init(id: category.id, title: category.label, behaviours: rows)
        }
        let rest = catalogue.behaviours.filter { !pinnedIds.contains($0.id) && !privateIds.contains($0.categoryId) }
        result.others = ranked(rest, snapshot: snapshot, day: day)
        result.turnedOff = catalogue.behaviours.filter { item in
            privateIds.contains(item.categoryId) && !pinnedIds.contains(item.id) && snapshot.entries.contains {
                $0.behaviourId == item.id && $0.journalDate == day && !$0.deleted
            }
        }
        return result
    }

    static func loggedCount(_ snapshot: JournalSnapshot, day: String) -> Int {
        snapshot.entries.filter { $0.journalDate == day && !$0.deleted && $0.response?.answer != nil }.count
    }

    private static func order(_ id: String) -> Int { defaultPins.firstIndex(of: id) ?? defaultPins.count }

    private static func ranked(_ items: [JournalBehaviourData], snapshot: JournalSnapshot,
                               day: String) -> [JournalBehaviourData] {
        let goals = snapshot.goals.joined(separator: " ").lowercased()
        let relevant = goalRules.filter { rule in rule.words.contains { goals.contains($0) } }
            .reduce(into: Set<String>()) { $0.formUnion($1.behaviours) }
        let recentStart = JournalDay.shift(day, by: -29)
        let recent = Set(snapshot.entries.filter {
            !$0.deleted && $0.response?.answer != nil && $0.journalDate >= recentStart && $0.journalDate < day
        }.map(\.behaviourId))
        func score(_ item: JournalBehaviourData) -> Int {
            (relevant.contains(item.id) ? 2 : 0) + (recent.contains(item.id) ? 1 : 0)
        }
        return items.sorted { score($0) == score($1) ? $0.id < $1.id : score($0) > score($1) }
    }
}

enum JournalDay {
    struct Item: Identifiable {
        let id: String
        let letter: String
        let number: String
    }

    static let parser = formatter("yyyy-MM-dd", locale: Locale(identifier: "en_US_POSIX"))
    private static let formatters = OSAllocatedUnfairLock(uncheckedState: [String: DateFormatter]())
    private static let quickYears = 1600...9998

    private static func formatter(_ format: String, locale: Locale) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .gmt
        formatter.dateFormat = format
        return formatter
    }

    private static func formatter(_ format: String) -> DateFormatter {
        let locale = Locale.current
        let key = "\(locale.identifier) \(format)"
        return formatters.withLockUnchecked { known in
            if let formatter = known[key] { return formatter }
            let created = formatter(format, locale: locale)
            known[key] = created
            return created
        }
    }

    static func digits(_ bytes: Slice<UnsafeBufferPointer<UInt8>>) -> Int? {
        var value = 0
        for byte in bytes {
            guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") else { return nil }
            value = value * 10 + Int(byte - UInt8(ascii: "0"))
        }
        return value
    }

    static func number(_ bytes: UnsafeBufferPointer<UInt8>) -> Int? {
        guard bytes.count == 10, bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-"),
              let year = digits(bytes[0..<4]), quickYears.contains(year),
              let month = digits(bytes[5..<7]), (1...12).contains(month),
              let day = digits(bytes[8..<10]), (1...length(of: month, in: year)).contains(day) else { return nil }
        let shiftedYear = month > 2 ? year : year - 1
        let century = shiftedYear / 100
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        return 365 * shiftedYear + shiftedYear / 4 - century + century / 4 + dayOfYear - 719_468
    }

    private static func number(_ day: String) -> Int? {
        day.utf8.withContiguousStorageIfAvailable { number($0) } ?? nil
    }

    private static func length(of month: Int, in year: Int) -> Int {
        guard month == 2 else { return [4, 6, 9, 11].contains(month) ? 30 : 31 }
        return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
    }

    static func text(_ number: Int) -> String {
        let shifted = number + 719_468
        let era = shifted / 146_097
        let dayOfEra = shifted % 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shiftedMonth = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * shiftedMonth + 2) / 5 + 1
        let month = shiftedMonth < 10 ? shiftedMonth + 3 : shiftedMonth - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        return String(unsafeUninitializedCapacity: 10) { buffer in
            var rest = ((year * 100) + month) * 100 + day
            for index in [9, 8, 6, 5, 3, 2, 1, 0] {
                buffer[index] = UInt8(ascii: "0") + UInt8(rest % 10)
                rest /= 10
            }
            buffer[4] = UInt8(ascii: "-")
            buffer[7] = UInt8(ascii: "-")
            return 10
        }
    }

    static func date(_ day: String) -> Date {
        if let number = number(day) { return Date(timeIntervalSince1970: Double(number) * 86400) }
        return parser.date(from: day) ?? .distantPast
    }

    static func shift(_ day: String, by days: Int) -> String {
        if let number = number(day) { return text(number + days) }
        return JournalCoding.day(date(day).addingTimeInterval(Double(days) * 86400), timezone: "UTC")
    }

    static func week(endingOn today: String) -> [Item] {
        let end = date(today)
        return (0..<7).reversed().map { offset in
            let value = end.addingTimeInterval(Double(-offset) * 86400)
            return Item(id: JournalCoding.day(value, timezone: "UTC"),
                        letter: String(formatter("EEEEE").string(from: value)),
                        number: formatter("d").string(from: value))
        }
    }

    static func title(_ day: String, today: String) -> String {
        if day == today { return "Today" }
        if day == previous(today) { return "Yesterday" }
        return formatter("EEE d MMM").string(from: date(day))
    }

    static func longTitle(_ day: String) -> String { formatter("EEEE d MMMM").string(from: date(day)) }
    static func dayNumber(_ day: String) -> String { formatter("d").string(from: date(day)) }
    static func monthTitle(_ day: String) -> String { formatter("MMMM yyyy").string(from: date(day)) }
    static func previous(_ day: String) -> String { shift(day, by: -1) }
    static func next(_ day: String) -> String { shift(day, by: 1) }
    static func monthStart(_ day: String) -> String { String(day.prefix(8)) + "01" }

    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    static func shiftMonth(_ day: String, by months: Int) -> String {
        let moved = utcCalendar.date(byAdding: .month, value: months, to: date(monthStart(day))) ?? date(day)
        return JournalCoding.day(moved, timezone: "UTC")
    }

    static func weekdaySymbols(firstWeekday: Int) -> [String] {
        let symbols = formatter("EEEEE").veryShortStandaloneWeekdaySymbols ?? []
        guard symbols.count == 7 else { return symbols }
        return Array(symbols[(firstWeekday - 1)...] + symbols[..<(firstWeekday - 1)])
    }

    static func monthGrid(_ day: String, firstWeekday: Int) -> [String?] {
        let calendar = utcCalendar
        let start = date(monthStart(day))
        let count = calendar.range(of: .day, in: .month, for: start)?.count ?? 0
        let blanks = (calendar.component(.weekday, from: start) - firstWeekday + 7) % 7
        let days = (0..<count).map { JournalCoding.day(start.addingTimeInterval(Double($0) * 86400), timezone: "UTC") as String? }
        return Array(repeating: nil, count: blanks) + days
    }
}
