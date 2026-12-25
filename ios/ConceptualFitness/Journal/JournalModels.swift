import Foundation
import os

struct JournalCatalogueData: Codable {
    let version: Int
    let schemaVersion: Int
    let categories: [JournalCategoryData]
    let behaviours: [JournalBehaviourData]
    let units: [JournalUnitData]
}

struct JournalCategoryData: Codable, Identifiable {
    let id: String
    let label: String
    let requiresOptIn: Bool
}

struct JournalUnitData: Codable {
    let id: String
    let label: String
    let canonicalUnit: String
    let multiplier: Double
}

struct JournalFieldData: Codable, Identifiable {
    let id: String
    let label: String
    let inputType: String
    let minimum: Double?
    let maximum: Double?
    let units: [String]
    let ratingLabels: [String]
}

struct JournalBehaviourData: Codable, Identifiable {
    let id: String
    let categoryId: String
    let label: String
    let question: String
    let answer: JournalFieldData
    let details: [JournalFieldData]
    let presentation: String
    let discreetLabel: String
    let statisticalInput: Bool
    var displayLabel: String { presentation == "discreet" ? discreetLabel : label }
}

enum JournalScalar: Codable, Equatable {
    case boolean(Bool), number(Double), text(String)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) { self = .boolean(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else { self = .text(try container.decode(String.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .boolean(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .text(let value): try container.encode(value)
        }
    }

    var text: String {
        switch self {
        case .boolean(let value): value ? "Yes" : "No"
        case .number(let value): value.rounded() == value ? String(Int(value)) : String(value)
        case .text(let value): value
        }
    }
}

struct JournalAnswerData: Codable, Equatable {
    let type: String
    let value: JournalScalar
    var unit: String?
}

struct JournalResponseData: Codable {
    var schemaVersion = 1
    var kind = "manual"
    var catalogueVersion: Int
    var journalDate: String
    var timezone: String
    var recordedAt: String
    var observedAt: String?
    var behaviourId: String
    var answer: JournalAnswerData?
    var details: [String: JournalAnswerData] = [:]
    var missingReason: String?
}

extension JournalResponseData {
    static func updating(_ existing: JournalResponseData?, behaviourId: String, day: String, catalogueVersion: Int,
                         timezone: String, answer: JournalAnswerData?, details: [String: JournalAnswerData] = [:],
                         missingReason: String? = nil) -> JournalResponseData {
        let keptDetails = answer?.value == .boolean(false) ? [:] : details
        return JournalResponseData(
            catalogueVersion: catalogueVersion, journalDate: day, timezone: existing?.timezone ?? timezone,
            recordedAt: existing?.recordedAt ?? JournalCoding.timestamp(), observedAt: existing?.observedAt,
            behaviourId: behaviourId, answer: answer, details: answer == nil ? [:] : keptDetails,
            missingReason: answer == nil ? missingReason : nil)
    }
}

protocol JournalEdit {
    var editedAt: String { get }
    var mutationId: String { get }
}

extension JournalEdit {
    func supersedes(_ local: Self) -> Bool {
        local.mutationId == mutationId
            || JournalCoding.newer(editedAt, mutationId, than: local.editedAt, local.mutationId)
    }
}

struct JournalEntryData: JournalEdit, Codable, Identifiable {
    var journalDate: String
    var behaviourId: String
    var editedAt: String
    var mutationId: String
    var deleted: Bool
    var response: JournalResponseData?
    var revision: Int = 0
    var pending = false
    var id: String { "\(journalDate)/\(behaviourId)" }
}

struct JournalSettingData: JournalEdit, Codable, Identifiable {
    var key: String
    var value: Bool
    var editedAt: String
    var mutationId: String
    var revision: Int = 0
    var pending = false
    var id: String { key }
}

struct JournalCompletionData: JournalEdit, Codable, Identifiable {
    var journalDate: String
    var completed: Bool
    var firstCompletedAt: String
    var timezone: String
    var editedAt: String
    var mutationId: String
    var revision: Int = 0
    var pending = false
    var id: String { journalDate }
}

struct JournalEntryWrite: Encodable {
    let journalDate: String
    let behaviourId: String
    let editedAt: String
    let mutationId: String
    let deleted: Bool
    let response: JournalResponseData?
    init(_ entry: JournalEntryData) {
        journalDate = entry.journalDate; behaviourId = entry.behaviourId
        editedAt = entry.editedAt; mutationId = entry.mutationId
        deleted = entry.deleted; response = entry.response
    }
}

struct JournalSettingWrite: Encodable {
    let key: String
    let value: Bool
    let editedAt: String
    let mutationId: String
    init(_ setting: JournalSettingData) {
        key = setting.key; value = setting.value
        editedAt = setting.editedAt; mutationId = setting.mutationId
    }
}

struct JournalCompletionWrite: Encodable {
    let journalDate: String
    let completed: Bool
    let firstCompletedAt: String
    let timezone: String
    let editedAt: String
    let mutationId: String
    init(_ completion: JournalCompletionData) {
        journalDate = completion.journalDate; completed = completion.completed
        firstCompletedAt = completion.firstCompletedAt; timezone = completion.timezone
        editedAt = completion.editedAt; mutationId = completion.mutationId
    }
}

struct JournalPush: Encodable {
    let entries: [JournalEntryWrite]
    let preferences: [JournalSettingWrite]
    let completions: [JournalCompletionWrite]

    init(entries: [JournalEntryData], preferences: [JournalSettingData], completions: [JournalCompletionData] = []) {
        self.entries = entries.map(JournalEntryWrite.init)
        self.preferences = preferences.map(JournalSettingWrite.init)
        self.completions = completions.map(JournalCompletionWrite.init)
    }

    var mutationIDs: Set<String> {
        Set(entries.map(\.mutationId) + preferences.map(\.mutationId) + completions.map(\.mutationId))
    }
}

struct JournalChange: Decodable {
    let entry: JournalEntryData?
    let setting: JournalSettingData?
    let completion: JournalCompletionData?

    enum CodingKeys: String, CodingKey { case kind }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        entry = kind == "entry" ? try JournalEntryData(from: decoder) : nil
        completion = kind == "completion" ? try JournalCompletionData(from: decoder) : nil
        setting = kind == "preference" ? try JournalSettingData(from: decoder) : nil
    }
}

struct JournalPage: Decodable {
    let changes: [JournalChange]
    let cursor: Int
    let hasMore: Bool
    let timezone: String
    let today: String
    let goals: [String]
    let analysisRevision: Int
    let catalogueVersion: Int?
}

struct JournalReceipt: Decodable {
    let acknowledgements: [JournalChange]
}

struct JournalSnapshot: Codable {
    var catalogue: JournalCatalogueData?
    var timezone: String?
    var goals: [String] = []
    var entries: [JournalEntryData] = []
    var preferences: [JournalSettingData] = []
    var completions: [JournalCompletionData] = []
    var cursor = 0
    var analysisRevision = 0
}

extension JournalSnapshot {
    enum CodingKeys: String, CodingKey {
        case catalogue, timezone, goals, entries, preferences, completions, cursor, analysisRevision
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        catalogue = try values.decodeIfPresent(JournalCatalogueData.self, forKey: .catalogue)
        timezone = try values.decodeIfPresent(String.self, forKey: .timezone)
        goals = try values.decode([String].self, forKey: .goals)
        entries = try values.decode([JournalEntryData].self, forKey: .entries)
        preferences = try values.decode([JournalSettingData].self, forKey: .preferences)
        completions = try values.decodeIfPresent([JournalCompletionData].self, forKey: .completions) ?? []
        cursor = try values.decode(Int.self, forKey: .cursor)
        analysisRevision = try values.decode(Int.self, forKey: .analysisRevision)
    }
}

extension JournalSnapshot {
    private struct EntryKey: Hashable {
        let journalDate: String
        let behaviourId: String
    }

    mutating func replaceEntry(with entry: JournalEntryData) {
        entries.removeAll { $0.behaviourId == entry.behaviourId && $0.journalDate == entry.journalDate }
        entries.append(entry)
    }

    /// Moves the dates of unsent changes that are later than `now` back to it, and says if there were any.
    mutating func redate(_ mutationIDs: Set<String>, laterThan now: Date) -> Bool {
        let stamp = JournalCoding.timestamp(now)
        var hasChanged = false
        func pullBack(_ value: inout String) {
            guard JournalCoding.instant(value) > now else { return }
            value = stamp
            hasChanged = true
        }
        for index in entries.indices where entries[index].pending && mutationIDs.contains(entries[index].mutationId) {
            pullBack(&entries[index].editedAt)
            guard var response = entries[index].response else { continue }
            pullBack(&response.recordedAt)
            entries[index].response = response
        }
        for index in preferences.indices
            where preferences[index].pending && mutationIDs.contains(preferences[index].mutationId) {
            pullBack(&preferences[index].editedAt)
        }
        for index in completions.indices
            where completions[index].pending && mutationIDs.contains(completions[index].mutationId) {
            pullBack(&completions[index].editedAt)
            pullBack(&completions[index].firstCompletedAt)
        }
        return hasChanged
    }

    mutating func merge(_ changes: [JournalChange]) {
        guard !changes.isEmpty else { return }
        var positions = Dictionary(entries.enumerated().map {
            (EntryKey(journalDate: $1.journalDate, behaviourId: $1.behaviourId), $0)
        }) { first, _ in first }
        for change in changes {
            if let remote = change.entry {
                let key = EntryKey(journalDate: remote.journalDate, behaviourId: remote.behaviourId)
                if let index = positions[key] {
                    if remote.supersedes(entries[index]) { entries[index] = remote }
                } else {
                    positions[key] = entries.count
                    entries.append(remote)
                }
            }
            if let remote = change.setting {
                if let index = preferences.firstIndex(where: { $0.key == remote.key }) {
                    if remote.supersedes(preferences[index]) { preferences[index] = remote }
                } else { preferences.append(remote) }
            }
            if let remote = change.completion {
                if let index = completions.firstIndex(where: { $0.id == remote.id }) {
                    let local = completions[index]
                    var winner = remote.supersedes(local) ? remote : local
                    let earliest = JournalCoding.instant(remote.firstCompletedAt) < JournalCoding.instant(local.firstCompletedAt)
                        ? remote : local
                    winner.firstCompletedAt = earliest.firstCompletedAt
                    winner.timezone = earliest.timezone
                    completions[index] = winner
                } else { completions.append(remote) }
            }
        }
    }
}

enum JournalCoding {
    static let fractionalSeconds = DashboardFormatters.fractionalInternetDateTime
    static let wholeSeconds = DashboardFormatters.internetDateTime
    private static let zones = OSAllocatedUnfairLock(initialState: [String: TimeZone]())
    private static let quickRange = 0.0..<4_102_444_800.0

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }
    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
    @concurrent static func decodeInBackground<Value: Decodable & Sendable>(_ type: Value.Type, from data: Data) async throws -> Value {
        try decoder().decode(type, from: data)
    }
    static func timestamp(_ date: Date = Date()) -> String { fractionalSeconds.string(from: date) }
    static func instant(_ value: String) -> Date {
        if let date = value.utf8.withContiguousStorageIfAvailable(quickInstant) ?? nil { return date }
        return fractionalSeconds.date(from: value) ?? wholeSeconds.date(from: value) ?? .distantPast
    }
    static func newer(_ stamp: String, _ token: String, than otherStamp: String, _ otherToken: String) -> Bool {
        let first = instant(stamp), second = instant(otherStamp)
        return first == second ? token > otherToken : first > second
    }
    static func day(_ date: Date, timezone: String) -> String {
        let seconds = ((date.timeIntervalSince1970 * 1000).rounded() / 1000).rounded(.down)
        guard quickRange.contains(seconds), let zone = zone(timezone) else { return formattedDay(date, timezone: timezone) }
        let local = seconds + Double(zone.secondsFromGMT(for: Date(timeIntervalSince1970: seconds)))
        return JournalDay.text(Int((local / 86400).rounded(.down)))
    }

    private static func formattedDay(_ date: Date, timezone: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: timezone)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private static func zone(_ identifier: String) -> TimeZone? {
        zones.withLock { known in
            if let zone = known[identifier] { return zone }
            let zone = TimeZone(identifier: identifier)
            known[identifier] = zone
            return zone
        }
    }

    private static func quickInstant(_ bytes: UnsafeBufferPointer<UInt8>) -> Date? {
        guard bytes.count >= 20, bytes[10] == UInt8(ascii: "T"), bytes[13] == UInt8(ascii: ":"),
              bytes[16] == UInt8(ascii: ":"),
              let day = JournalDay.number(UnsafeBufferPointer(rebasing: bytes[..<10])),
              let hour = JournalDay.digits(bytes[11..<13]), hour < 24,
              let minute = JournalDay.digits(bytes[14..<16]), minute < 60,
              let second = JournalDay.digits(bytes[17..<19]), second < 60 else { return nil }
        var index = 19
        var milliseconds = 0
        if bytes[index] == UInt8(ascii: ".") {
            let start = index + 1
            index = bytes[start...].firstIndex { !(UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) } ?? bytes.count
            guard (1...9).contains(index - start) else { return nil }
            for place in 0..<3 {
                milliseconds = milliseconds * 10 + (start + place < index ? Int(bytes[start + place] - UInt8(ascii: "0")) : 0)
            }
        }
        guard bytes[index...].elementsEqual("Z".utf8) || bytes[index...].elementsEqual("+00:00".utf8) else { return nil }
        let seconds = day * 86400 + hour * 3600 + minute * 60 + second
        return Date(timeIntervalSince1970: Double(seconds * 1000 + milliseconds) / 1000)
    }
}

extension JournalEntryData {
    enum CodingKeys: String, CodingKey {
        case journalDate, behaviourId, editedAt, mutationId, deleted, response, revision, pending
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        journalDate = try values.decode(String.self, forKey: .journalDate)
        behaviourId = try values.decode(String.self, forKey: .behaviourId)
        editedAt = try values.decode(String.self, forKey: .editedAt)
        mutationId = try values.decode(String.self, forKey: .mutationId)
        deleted = try values.decode(Bool.self, forKey: .deleted)
        response = try values.decodeIfPresent(JournalResponseData.self, forKey: .response)
        revision = try values.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        pending = try values.decodeIfPresent(Bool.self, forKey: .pending) ?? false
    }
}

extension JournalCompletionData {
    enum CodingKeys: String, CodingKey {
        case journalDate, completed, firstCompletedAt, timezone, editedAt, mutationId, revision, pending
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        journalDate = try values.decode(String.self, forKey: .journalDate)
        completed = try values.decode(Bool.self, forKey: .completed)
        firstCompletedAt = try values.decode(String.self, forKey: .firstCompletedAt)
        timezone = try values.decode(String.self, forKey: .timezone)
        editedAt = try values.decode(String.self, forKey: .editedAt)
        mutationId = try values.decode(String.self, forKey: .mutationId)
        revision = try values.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        pending = try values.decodeIfPresent(Bool.self, forKey: .pending) ?? false
    }
}

extension JournalSettingData {
    enum CodingKeys: String, CodingKey { case key, value, editedAt, mutationId, revision, pending }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        key = try values.decode(String.self, forKey: .key)
        value = try values.decode(Bool.self, forKey: .value)
        editedAt = try values.decode(String.self, forKey: .editedAt)
        mutationId = try values.decode(String.self, forKey: .mutationId)
        revision = try values.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        pending = try values.decodeIfPresent(Bool.self, forKey: .pending) ?? false
    }
}

private struct JournalFileHeader: Encodable {
    let catalogue: JournalCatalogueData?
    let timezone: String?
    let goals: [String]
    let preferences: [JournalSettingData]
    let cursor: Int
    let analysisRevision: Int
}

enum JournalFile {
    static func encode(_ snapshot: JournalSnapshot) throws -> Data {
        let header = try JournalCoding.encoder().encode(JournalFileHeader(
            catalogue: snapshot.catalogue, timezone: snapshot.timezone, goals: snapshot.goals,
            preferences: snapshot.preferences, cursor: snapshot.cursor, analysisRevision: snapshot.analysisRevision))
        var writer = JournalFileWriter(capacity: header.count + 640 * snapshot.entries.count + 320 * snapshot.completions.count)
        writer.append(header.dropLast())
        writer.literal(#","entries":["#)
        for (index, entry) in snapshot.entries.enumerated() {
            writer.literal(index == 0 ? "{" : ",{")
            try writer.append(entry)
        }
        writer.literal(#"],"completions":["#)
        for (index, completion) in snapshot.completions.enumerated() {
            writer.literal(index == 0 ? "{" : ",{")
            writer.append(completion)
        }
        writer.literal("]}")
        return Data(writer.bytes)
    }

    static func decode(_ data: Data) throws -> JournalSnapshot {
        let quick = try? data.withUnsafeBytes { raw in
            var reader = JournalFileReader(bytes: raw.bindMemory(to: UInt8.self))
            return try reader.snapshot()
        }
        return try quick ?? JournalCoding.decoder().decode(JournalSnapshot.self, from: data)
    }
}

private struct JournalFileWriter {
    private(set) var bytes: [UInt8] = []

    init(capacity: Int) { bytes.reserveCapacity(capacity) }

    mutating func append(_ data: Data) { bytes.append(contentsOf: data) }

    mutating func literal(_ value: StaticString) {
        bytes.append(contentsOf: UnsafeBufferPointer(start: value.utf8Start, count: value.utf8CodeUnitCount))
    }

    mutating func append(_ entry: JournalEntryData) throws {
        text(#""journal_date":"#, entry.journalDate)
        text(#","behaviour_id":"#, entry.behaviourId)
        text(#","edited_at":"#, entry.editedAt)
        text(#","mutation_id":"#, entry.mutationId)
        flag(#","deleted":"#, entry.deleted)
        if let response = entry.response {
            literal(#","response":{"#)
            try append(response)
            literal("}")
        }
        integer(#","revision":"#, entry.revision)
        flag(#","pending":"#, entry.pending)
        literal("}")
    }

    mutating func append(_ completion: JournalCompletionData) {
        text(#""journal_date":"#, completion.journalDate)
        flag(#","completed":"#, completion.completed)
        text(#","first_completed_at":"#, completion.firstCompletedAt)
        text(#","timezone":"#, completion.timezone)
        text(#","edited_at":"#, completion.editedAt)
        text(#","mutation_id":"#, completion.mutationId)
        integer(#","revision":"#, completion.revision)
        flag(#","pending":"#, completion.pending)
        literal("}")
    }

    private mutating func append(_ response: JournalResponseData) throws {
        integer(#""schema_version":"#, response.schemaVersion)
        text(#","kind":"#, response.kind)
        integer(#","catalogue_version":"#, response.catalogueVersion)
        text(#","journal_date":"#, response.journalDate)
        text(#","timezone":"#, response.timezone)
        text(#","recorded_at":"#, response.recordedAt)
        if let observedAt = response.observedAt { text(#","observed_at":"#, observedAt) }
        text(#","behaviour_id":"#, response.behaviourId)
        if let answer = response.answer {
            literal(#","answer":"#)
            try append(answer)
        }
        literal(#","details":{"#)
        for (index, detail) in response.details.enumerated() {
            if index > 0 { literal(",") }
            append(detail.key)
            literal(":")
            try append(detail.value)
        }
        literal("}")
        if let reason = response.missingReason { text(#","missing_reason":"#, reason) }
    }

    private mutating func append(_ answer: JournalAnswerData) throws {
        text(#"{"type":"#, answer.type)
        switch answer.value {
        case .boolean(let value): flag(#","value":"#, value)
        case .text(let value): text(#","value":"#, value)
        case .number(let value):
            guard value.isFinite else {
                throw EncodingError.invalidValue(value, .init(codingPath: [], debugDescription: "Not a finite number"))
            }
            literal(#","value":"#)
            bytes.append(contentsOf: value.description.utf8)
        }
        if let unit = answer.unit { text(#","unit":"#, unit) }
        literal("}")
    }

    private mutating func text(_ key: StaticString, _ value: String) {
        literal(key)
        append(value)
    }

    private mutating func flag(_ key: StaticString, _ value: Bool) {
        literal(key)
        literal(value ? "true" : "false")
    }

    private mutating func integer(_ key: StaticString, _ value: Int) {
        literal(key)
        bytes.append(contentsOf: value.description.utf8)
    }

    private mutating func append(_ value: String) {
        bytes.append(UInt8(ascii: "\""))
        var value = value
        value.withUTF8 { characters in
            if characters.contains(where: { $0 < 0x20 || $0 == UInt8(ascii: "\"") || $0 == UInt8(ascii: "\\") }) {
                characters.forEach { escape($0) }
            } else {
                bytes.append(contentsOf: characters)
            }
        }
        bytes.append(UInt8(ascii: "\""))
    }

    private mutating func escape(_ character: UInt8) {
        switch character {
        case UInt8(ascii: "\""), UInt8(ascii: "\\"):
            bytes.append(UInt8(ascii: "\\"))
            bytes.append(character)
        case UInt8(ascii: "\n"): literal(#"\n"#)
        case UInt8(ascii: "\r"): literal(#"\r"#)
        case UInt8(ascii: "\t"): literal(#"\t"#)
        case ..<0x20:
            literal(character < 0x10 ? #"\u000"# : #"\u001"#)
            bytes.append(contentsOf: String(character & 0xF, radix: 16).utf8)
        default:
            bytes.append(character)
        }
    }
}

private struct JournalFileReader {
    struct Unsupported: Error {}

    struct Key {
        let bytes: UnsafeBufferPointer<UInt8>

        static func ~= (name: StaticString, key: Key) -> Bool {
            name.utf8CodeUnitCount == key.bytes.count && memcmp(name.utf8Start, key.bytes.baseAddress!, key.bytes.count) == 0
        }
    }

    let bytes: UnsafeBufferPointer<UInt8>
    private var index = 0

    init(bytes: UnsafeBufferPointer<UInt8>) { self.bytes = bytes }

    mutating func snapshot() throws -> JournalSnapshot {
        var entries: [JournalEntryData] = []
        var completions: [JournalCompletionData] = []
        var header = Data("{".utf8)
        try object { reader, key in
            if header.count > 1 { header.append(UInt8(ascii: ",")) }
            header.append(UInt8(ascii: "\""))
            header.append(contentsOf: key.bytes)
            header.append(contentsOf: Data(#"":"#.utf8))
            switch key {
            case "entries":
                try reader.array { entries.append(try $0.entry()) }
                header.append(contentsOf: Data("[]".utf8))
            case "completions":
                try reader.array { completions.append(try $0.completion()) }
                header.append(contentsOf: Data("[]".utf8))
            default:
                header.append(contentsOf: try reader.skipped())
            }
        }
        skipSpace()
        guard index == bytes.count else { throw Unsupported() }
        header.append(UInt8(ascii: "}"))
        var snapshot = try JournalCoding.decoder().decode(JournalSnapshot.self, from: header)
        snapshot.entries = entries
        snapshot.completions = completions
        return snapshot
    }

    private mutating func entry() throws -> JournalEntryData {
        var journalDate: String?, behaviourId: String?, editedAt: String?, mutationId: String?
        var deleted: Bool?
        var response: JournalResponseData?
        var revision = 0
        var pending = false
        try object { reader, key in
            switch key {
            case "journal_date": journalDate = try reader.string()
            case "behaviour_id": behaviourId = try reader.string()
            case "edited_at": editedAt = try reader.string()
            case "mutation_id": mutationId = try reader.string()
            case "deleted": deleted = try reader.flag()
            case "response": response = try reader.response()
            case "revision": revision = try reader.integer()
            case "pending": pending = try reader.flag()
            default: throw Unsupported()
            }
        }
        guard let journalDate, let behaviourId, let editedAt, let mutationId, let deleted else { throw Unsupported() }
        return JournalEntryData(journalDate: journalDate, behaviourId: behaviourId, editedAt: editedAt,
                                mutationId: mutationId, deleted: deleted, response: response, revision: revision,
                                pending: pending)
    }

    private mutating func completion() throws -> JournalCompletionData {
        var journalDate: String?, firstCompletedAt: String?, timezone: String?, editedAt: String?, mutationId: String?
        var completed: Bool?
        var revision = 0
        var pending = false
        try object { reader, key in
            switch key {
            case "journal_date": journalDate = try reader.string()
            case "completed": completed = try reader.flag()
            case "first_completed_at": firstCompletedAt = try reader.string()
            case "timezone": timezone = try reader.string()
            case "edited_at": editedAt = try reader.string()
            case "mutation_id": mutationId = try reader.string()
            case "revision": revision = try reader.integer()
            case "pending": pending = try reader.flag()
            default: throw Unsupported()
            }
        }
        guard let journalDate, let completed, let firstCompletedAt, let timezone, let editedAt, let mutationId
        else { throw Unsupported() }
        return JournalCompletionData(journalDate: journalDate, completed: completed, firstCompletedAt: firstCompletedAt,
                                     timezone: timezone, editedAt: editedAt, mutationId: mutationId, revision: revision,
                                     pending: pending)
    }

    private mutating func response() throws -> JournalResponseData {
        var schemaVersion: Int?, catalogueVersion: Int?
        var kind: String?, journalDate: String?, timezone: String?, recordedAt: String?, behaviourId: String?
        var observedAt: String?, missingReason: String?
        var answer: JournalAnswerData?
        var details: [String: JournalAnswerData]?
        try object { reader, key in
            switch key {
            case "schema_version": schemaVersion = try reader.integer()
            case "kind": kind = try reader.string()
            case "catalogue_version": catalogueVersion = try reader.integer()
            case "journal_date": journalDate = try reader.string()
            case "timezone": timezone = try reader.string()
            case "recorded_at": recordedAt = try reader.string()
            case "observed_at": observedAt = try reader.string()
            case "behaviour_id": behaviourId = try reader.string()
            case "answer": answer = try reader.answer()
            case "details": details = try reader.details()
            case "missing_reason": missingReason = try reader.string()
            default: throw Unsupported()
            }
        }
        guard let schemaVersion, let kind, let catalogueVersion, let journalDate, let timezone, let recordedAt,
              let behaviourId, let details else { throw Unsupported() }
        return JournalResponseData(schemaVersion: schemaVersion, kind: kind, catalogueVersion: catalogueVersion,
                                   journalDate: journalDate, timezone: timezone, recordedAt: recordedAt,
                                   observedAt: observedAt, behaviourId: behaviourId, answer: answer, details: details,
                                   missingReason: missingReason)
    }

    private mutating func details() throws -> [String: JournalAnswerData] {
        var details: [String: JournalAnswerData] = [:]
        try object { reader, key in
            guard let name = String(validating: key.bytes, as: UTF8.self) else { throw Unsupported() }
            details[name] = try reader.answer()
        }
        return details
    }

    private mutating func answer() throws -> JournalAnswerData {
        var type: String?, unit: String?
        var value: JournalScalar?
        try object { reader, key in
            switch key {
            case "type": type = try reader.string()
            case "value": value = try reader.scalar()
            case "unit": unit = try reader.string()
            default: throw Unsupported()
            }
        }
        guard let type, let value else { throw Unsupported() }
        return JournalAnswerData(type: type, value: value, unit: unit)
    }

    private mutating func scalar() throws -> JournalScalar {
        switch try peek() {
        case UInt8(ascii: "\""): .text(try string())
        case UInt8(ascii: "t"), UInt8(ascii: "f"): .boolean(try flag())
        default: .number(try number())
        }
    }

    private mutating func object(_ field: (inout JournalFileReader, Key) throws -> Void) throws {
        try expect(UInt8(ascii: "{"))
        if try peek() == UInt8(ascii: "}") { return index += 1 }
        while true {
            let key = Key(bytes: try plainCharacters())
            try expect(UInt8(ascii: ":"))
            _ = try peek()
            try field(&self, key)
            if try peek() == UInt8(ascii: "}") { return index += 1 }
            try expect(UInt8(ascii: ","))
        }
    }

    private mutating func array(_ element: (inout JournalFileReader) throws -> Void) throws {
        try expect(UInt8(ascii: "["))
        if try peek() == UInt8(ascii: "]") { return index += 1 }
        while true {
            try element(&self)
            if try peek() == UInt8(ascii: "]") { return index += 1 }
            try expect(UInt8(ascii: ","))
        }
    }

    private mutating func string() throws -> String {
        let (characters, isEscaped) = try quoted()
        let value = isEscaped ? String(validating: try unescaped(characters), as: UTF8.self)
            : String(validating: characters, as: UTF8.self)
        guard let value else { throw Unsupported() }
        return value
    }

    private mutating func plainCharacters() throws -> UnsafeBufferPointer<UInt8> {
        let (characters, isEscaped) = try quoted()
        guard !isEscaped else { throw Unsupported() }
        return characters
    }

    private mutating func quoted() throws -> (characters: UnsafeBufferPointer<UInt8>, isEscaped: Bool) {
        try expect(UInt8(ascii: "\""))
        let start = index
        var isEscaped = false
        while index < bytes.count, bytes[index] != UInt8(ascii: "\"") {
            guard bytes[index] >= 0x20 else { throw Unsupported() }
            if bytes[index] == UInt8(ascii: "\\") {
                isEscaped = true
                index += 1
            }
            index += 1
        }
        guard index < bytes.count else { throw Unsupported() }
        defer { index += 1 }
        return (UnsafeBufferPointer(rebasing: bytes[start..<index]), isEscaped)
    }

    private func unescaped(_ characters: UnsafeBufferPointer<UInt8>) throws -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(characters.count)
        var position = 0
        while position < characters.count {
            if characters[position] == UInt8(ascii: "\\") {
                position += 1
                switch characters[position] {
                case UInt8(ascii: "/"), UInt8(ascii: "\""), UInt8(ascii: "\\"): result.append(characters[position])
                case UInt8(ascii: "n"): result.append(UInt8(ascii: "\n"))
                case UInt8(ascii: "r"): result.append(UInt8(ascii: "\r"))
                case UInt8(ascii: "t"): result.append(UInt8(ascii: "\t"))
                default: throw Unsupported()
                }
            } else {
                result.append(characters[position])
            }
            position += 1
        }
        return result
    }

    private mutating func flag() throws -> Bool {
        for (literal, value) in [("true", true), ("false", false)] as [(StaticString, Bool)]
        where bytes.count - index >= literal.utf8CodeUnitCount
            && memcmp(bytes.baseAddress! + index, literal.utf8Start, literal.utf8CodeUnitCount) == 0 {
            index += literal.utf8CodeUnitCount
            return value
        }
        throw Unsupported()
    }

    private mutating func integer() throws -> Int {
        let isNegative = bytes[index] == UInt8(ascii: "-")
        if isNegative { index += 1 }
        let digits = try digits()
        guard digits.count <= 15, digits.count == 1 || digits.first != UInt8(ascii: "0"), index < bytes.count,
              ![UInt8(ascii: "."), UInt8(ascii: "e"), UInt8(ascii: "E")].contains(bytes[index]),
              let value = JournalDay.digits(digits) else { throw Unsupported() }
        return isNegative ? -value : value
    }

    private mutating func number() throws -> Double {
        let start = index
        if bytes[index] == UInt8(ascii: "-") { index += 1 }
        let whole = try digits()
        guard whole.count == 1 || whole.first != UInt8(ascii: "0") else { throw Unsupported() }
        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            index += 1
            _ = try digits()
        }
        guard index < bytes.count, bytes[index] != UInt8(ascii: "e"), bytes[index] != UInt8(ascii: "E"),
              let value = Double(String(decoding: bytes[start..<index], as: UTF8.self)) else { throw Unsupported() }
        return value
    }

    private mutating func digits() throws -> Slice<UnsafeBufferPointer<UInt8>> {
        let start = index
        while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) { index += 1 }
        guard index > start else { throw Unsupported() }
        return bytes[start..<index]
    }

    private mutating func skipped() throws -> Slice<UnsafeBufferPointer<UInt8>> {
        let start = index
        var depth = 0
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "\""):
                index += 1
                while index < bytes.count, bytes[index] != UInt8(ascii: "\"") {
                    index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1
                }
            case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
            case UInt8(ascii: ",") where depth == 0: return bytes[start..<index]
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                if depth == 0 { return bytes[start..<index] }
                depth -= 1
            default: break
            }
            index += 1
        }
        throw Unsupported()
    }

    private mutating func skipSpace() {
        while index < bytes.count, bytes[index] <= 0x20, [0x20, 0x0A, 0x0D, 0x09].contains(bytes[index]) { index += 1 }
    }

    private mutating func peek() throws -> UInt8 {
        skipSpace()
        guard index < bytes.count else { throw Unsupported() }
        return bytes[index]
    }

    private mutating func expect(_ byte: UInt8) throws {
        guard try peek() == byte else { throw Unsupported() }
        index += 1
    }
}
