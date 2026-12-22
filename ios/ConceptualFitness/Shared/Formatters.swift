import Foundation

extension String {
    var displayTitle: String {
        split(separator: "_")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}

enum DashboardFormatters {
    static let workoutTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    static let lastSyncedTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    static let shortDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    static func parseBackendDateTime(_ value: String?) -> Date? {
        guard let value else { return nil }
        if let date = FixedFormatDateParser.timestamp(value) {
            return date
        }
        if let date = ISO8601DateFormatter.backend.date(from: value) {
            return date
        }
        if let date = ISO8601DateFormatter.fractionalBackend.date(from: value) {
            return date
        }
        if let date = backendLocalDateTime.date(from: value) {
            return date
        }
        return backendLocalFractionalDateTime.date(from: value)
    }

    private static let backendLocalDateTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter
    }()

    private static let backendLocalFractionalDateTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSS"
        return formatter
    }()
}

enum FixedFormatDateParser {
    private static let secondsFrom1970To2001 = 978_307_200.0
    private static let secondsPerDay = 86_400

    static func day(_ value: String, in timeZone: TimeZone) -> Date? {
        var value = value
        return value.withUTF8 { text in
            guard text.count == 10, let days = daysSince1970(text) else { return nil }
            let midnightUTC = Date(timeIntervalSince1970: Double(days * secondsPerDay))
            let offsetBefore = timeZone.secondsFromGMT(for: midnightUTC.addingTimeInterval(-Double(secondsPerDay)))
            let offsetAfter = timeZone.secondsFromGMT(for: midnightUTC.addingTimeInterval(Double(secondsPerDay)))
            guard offsetBefore == offsetAfter else { return nil }
            return midnightUTC.addingTimeInterval(-Double(offsetBefore))
        }
    }

    static func timestamp(_ value: String) -> Date? {
        var value = value
        return value.withUTF8 { text in
            guard text.count >= 19,
                  let days = daysSince1970(text),
                  text[10] == UInt8(ascii: "T"),
                  text[13] == UInt8(ascii: ":"),
                  text[16] == UInt8(ascii: ":"),
                  let hour = number(text, at: 11, count: 2), hour < 24,
                  let minute = number(text, at: 14, count: 2), minute < 60,
                  let second = number(text, at: 17, count: 2), second < 60
            else { return nil }

            var index = 19
            var milliseconds = 0
            if index < text.count, text[index] == UInt8(ascii: ".") {
                index += 1
                let fractionStart = index
                var scale = 100
                while index < text.count, let digit = digit(text[index]) {
                    milliseconds += digit * scale
                    scale /= 10
                    index += 1
                }
                guard (1...6).contains(index - fractionStart) else { return nil }
            }

            guard let offset = zoneOffset(text, at: index) else { return nil }
            let seconds = days * secondsPerDay + hour * 3600 + minute * 60 + second - offset
            return Date(timeIntervalSinceReferenceDate: Double(seconds * 1000 + milliseconds) / 1000 - secondsFrom1970To2001)
        }
    }

    private static func zoneOffset(_ text: UnsafeBufferPointer<UInt8>, at index: Int) -> Int? {
        switch text.count - index {
        case 0:
            return 0
        case 1:
            return text[index] == UInt8(ascii: "Z") ? 0 : nil
        case 6:
            guard text[index + 3] == UInt8(ascii: ":"),
                  let hours = number(text, at: index + 1, count: 2), hours < 15,
                  let minutes = number(text, at: index + 4, count: 2), minutes < 60
            else { return nil }
            let offset = hours * 3600 + minutes * 60
            switch text[index] {
            case UInt8(ascii: "+"): return offset
            case UInt8(ascii: "-"): return -offset
            default: return nil
            }
        default:
            return nil
        }
    }

    private static func daysSince1970(_ text: UnsafeBufferPointer<UInt8>) -> Int? {
        guard text[4] == UInt8(ascii: "-"),
              text[7] == UInt8(ascii: "-"),
              let year = number(text, at: 0, count: 4), (1970...2199).contains(year),
              let month = number(text, at: 5, count: 2), (1...12).contains(month),
              let day = number(text, at: 8, count: 2), day >= 1, day <= dayCount(year: year, month: month)
        else { return nil }
        let shiftedYear = month > 2 ? year : year - 1
        let shiftedMonth = month > 2 ? month - 3 : month + 9
        let dayOfYear = (153 * shiftedMonth + 2) / 5 + day - 1
        let leapDays = shiftedYear / 4 - shiftedYear / 100 + shiftedYear / 400
        return shiftedYear * 365 + leapDays + dayOfYear - 719_468
    }

    private static func dayCount(year: Int, month: Int) -> Int {
        switch month {
        case 2:
            return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
        case 4, 6, 9, 11:
            return 30
        default:
            return 31
        }
    }

    private static func number(_ text: UnsafeBufferPointer<UInt8>, at start: Int, count: Int) -> Int? {
        var result = 0
        for index in start..<(start + count) {
            guard let digit = digit(text[index]) else { return nil }
            result = result * 10 + digit
        }
        return result
    }

    private static func digit(_ character: UInt8) -> Int? {
        let value = Int(character) - 48
        return (0...9).contains(value) ? value : nil
    }
}

extension ISO8601DateFormatter {
    static let backend: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static let fractionalBackend: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}
