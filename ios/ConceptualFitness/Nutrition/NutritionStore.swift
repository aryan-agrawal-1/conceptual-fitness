import Foundation
import OSLog

/// Keeps food and water on this device, so logging works offline, and syncs it with the account.
@MainActor
final class NutritionStore: ObservableObject {
    @Published private(set) var snapshot = NutritionSnapshot() {
        didSet { days = NutritionDay.byDate(snapshot) }
    }
    @Published private(set) var isSyncing = false
    @Published private(set) var message: String?
    @Published private(set) var storageBlocked = false
    @Published var timezone = TimeZone.current.identifier

    private(set) var days: [String: NutritionDay] = [:]
    let catalogue: FoodCatalogue
    private let connection: InsightsConnection
    private let baseURL: URL
    private let fileURL: URL
    private let logger = Logger(subsystem: "ConceptualFitness", category: "Nutrition")
    private var worker: Task<Void, Never>?
    private var syncAgain = false
    private var isActive = true
    private var lastSyncFailed = false

    init(authStore: AuthStore, userID: String, fileURL: URL? = nil,
         perform: (@MainActor (URLRequest) async throws -> Data)? = nil) {
        connection = InsightsConnection(authStore: authStore, cache: nil, currentUserID: { userID }, perform: perform)
        catalogue = FoodCatalogue(connection: connection)
        baseURL = authStore.baseURL
        self.fileURL = fileURL ?? URL.applicationSupportDirectory.appending(path: "Nutrition/\(userID).json")
        restore()
    }

    var today: String { JournalCoding.day(Date(), timezone: timezone) }
    var needsRetry: Bool { lastSyncFailed || !snapshot.unsent.isEmpty || !snapshot.unsentCorrections.isEmpty }
    var isWaitingForFirstSync: Bool { !snapshot.hasSynced && days.isEmpty && !storageBlocked && message == nil }

    func day(_ date: String) -> NutritionDay { days[date] ?? NutritionDay() }

    func goals(on date: String) -> GoalValue { snapshot.goals(on: date) }
    func burned(on date: String) -> Double? { snapshot.burned[date] }

    func calorieRange(on date: String) -> CalorieRange? {
        CalorieRange(goals(on: date).balance, burned: burned(on: date))
    }

    /// The calories that fill the drink: the top of the goal, or else the usual amount.
    func fullCalories(on date: String) -> Double? {
        calorieRange(on: date)?.high ?? usualCalories(before: date)
    }

    /// Gets what was burned on a day that is too old to be refreshed with every sync.
    func loadBurned(on date: String) async {
        guard burned(on: date) == nil, date < JournalDay.shift(today, by: -Self.burnedDays) else { return }
        await refreshBurned(from: JournalDay.shift(date, by: -6), to: date)
    }

    private static let burnedDays = 30

    /// The range waits for this, but food and water don't depend on it, so a failure is only logged.
    private func refreshBurned(from start: String, to end: String) async {
        do {
            let url = URL(string: "/nutrition/burned?start=\(start)&end=\(end)", relativeTo: baseURL)!
            let response: BurnedDays = try await fetch(URLRequest(url: url.absoluteURL))
            var next = snapshot
            for day in response.days { next.burned[day.date] = day.burnedKcal }
            if next.burned != snapshot.burned { _ = persist(next) }
        } catch let error where InsightsConnection.isCancellation(error) {
        } catch {
            logger.error("Calories burned refresh failed; status=\(InsightsConnection.status(error)); reason=request_failure")
        }
    }

    /// Starts today, so earlier days keep the goals they had.
    @discardableResult
    func saveGoals(_ value: GoalValue) -> Bool {
        value == goals(on: today) || edit { $0.setGoals(value, from: today) }
    }

    /// The average of the logged days in the week before a date.
    func usualCalories(before date: String) -> Double? {
        let known = JournalDay.week(endingOn: JournalDay.previous(date)).compactMap { day($0.id).total(.calories) }
        return known.isEmpty ? nil : known.reduce(0, +) / Double(known.count)
    }

    @discardableResult
    func saveFood(_ value: FoodValue, id: String? = nil) -> Bool {
        edit { $0.edit(\.food, id: id ?? Self.newID(), value: value) }
    }

    @discardableResult
    func deleteFood(_ id: String) -> Bool {
        edit { $0.edit(\.food, id: id, value: nil) }
    }

    @discardableResult
    func addWater(_ milliliters: Double, on date: String) -> Bool {
        let now = Date()
        let value = WaterValue(
            entryDate: date,
            loggedAt: JournalCoding.timestamp(date == today ? now : NutritionTime.sameTime(as: now, on: date, timezone: timezone)),
            amountMl: milliliters
        )
        return edit { $0.edit(\.water, id: Self.newID(), value: value) }
    }

    @discardableResult
    func deleteWater(_ id: String) -> Bool {
        edit { $0.edit(\.water, id: id, value: nil) }
    }

    /// Changes what an imported food shows here. The app it came from keeps its own version.
    @discardableResult
    func correctFood(_ id: String, _ change: (inout FoodCorrection) -> Void) -> Bool {
        edit { $0.correct(\.food, id: id, change) }
    }

    @discardableResult
    func countWater(_ id: String, _ counts: Bool) -> Bool {
        edit { $0.correct(\.water, id: id) { $0.counts = counts } }
    }

    func duplicate(of log: NutritionLog<FoodValue>) -> NutritionLog<FoodValue>? {
        guard let date = log.corrected.value?.entryDate, let id = day(date).duplicates[log.id] else { return nil }
        return day(date).food.first { $0.id == id }
    }

    @discardableResult
    func keepBoth(_ first: NutritionLog<FoodValue>, _ second: NutritionLog<FoodValue>) -> Bool {
        edit { snapshot in
            for log in [first, second] { snapshot.correct(\.food, id: log.id) { $0.counts = true } }
        }
    }

    func stop() {
        isActive = false
        worker?.cancel()
    }

    func synchronize() async {
        guard isActive, connection.isCurrent else { return }
        if storageBlocked { restore() }
        guard !storageBlocked else { return }
        guard !isSyncing else { syncAgain = true; return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            repeat {
                syncAgain = false
                try await pullChanges()
                let push = snapshot.nextPush()
                guard !push.isEmpty else { continue }
                do {
                    let receipt: NutritionReceipt = try await fetch(try connection.post("nutrition/sync", body: push))
                    try persistOrStop { $0.merge(receipt.acknowledgements) }
                } catch let error as HTTPResponseError where error.code == "clock_ahead" {
                    // The server has saved every change except the ones dated ahead of it.
                    try await pullChanges()
                    var next = snapshot
                    guard next.redate(push.ids, laterThan: Date()), persist(next) else { throw error }
                }
            } while syncAgain || !snapshot.nextPush().isEmpty
            lastSyncFailed = false
            message = nil
            await refreshBurned(from: JournalDay.shift(today, by: -Self.burnedDays), to: today)
            if syncAgain { worker = Task { [weak self] in await self?.synchronize() } }
        } catch let error where InsightsConnection.isCancellation(error) {
        } catch {
            lastSyncFailed = true
            message = Self.failureMessage(for: error)
            logger.error("Nutrition sync failed; status=\(InsightsConnection.status(error)); reason=request_failure")
        }
    }

    static func failureMessage(for error: Error) -> String {
        let response = error as? HTTPResponseError
        if response?.code == "clock_ahead" {
            return "Your device clock is ahead, so changes can’t sync. Set the date and time automatically in Settings. What you log stays on this device."
        }
        return response?.statusCode == 422
            ? "Some of what you logged couldn’t sync. It’s saved on this device."
            : "Nutrition couldn’t refresh. What you log stays on this device and syncs when you reconnect."
    }

    private func pullChanges() async throws {
        var hasMore = true
        while hasMore {
            try Task.checkCancellation()
            let url = URL(string: "/nutrition/changes?limit=500&after=\(snapshot.cursor)", relativeTo: baseURL)!
            let page: NutritionPage = try await fetch(URLRequest(url: url.absoluteURL))
            hasMore = page.hasMore
            let isUpToDate = page.changes.isEmpty && page.cursor == snapshot.cursor
            guard !isUpToDate || (!hasMore && !snapshot.hasSynced) else { continue }
            try persistOrStop {
                $0.merge(page.changes)
                $0.cursor = page.cursor
                $0.hasSynced = $0.hasSynced || !hasMore
            }
        }
    }

    private func fetch<Response: Decodable>(_ request: URLRequest) async throws -> Response {
        try JournalCoding.decoder().decode(Response.self, from: try await connection.perform(request))
    }

    private func edit(_ change: (inout NutritionSnapshot) -> Void) -> Bool {
        var next = snapshot
        change(&next)
        guard persist(next) else { return false }
        scheduleSync()
        return true
    }

    private func scheduleSync() {
        if isSyncing { syncAgain = true; return }
        worker?.cancel()
        worker = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            await self?.synchronize()
        }
    }

    private func restore() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            storageBlocked = false
            return
        }
        do {
            snapshot = try JSONDecoder().decode(NutritionSnapshot.self, from: Data(contentsOf: fileURL))
            storageBlocked = false
            message = nil
        } catch {
            storageBlocked = true
            message = "Your saved food and water couldn’t open. Unlock your device and retry. The saved file has been kept."
            logger.error("Nutrition restore failed; reason=local_storage")
        }
    }

    private func persistOrStop(_ change: (inout NutritionSnapshot) -> Void) throws {
        var next = snapshot
        change(&next)
        guard persist(next) else { throw CancellationError() }
    }

    private func persist(_ next: NutritionSnapshot) -> Bool {
        guard !storageBlocked, isActive, connection.isCurrent else { return false }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: fileURL, options: [.atomic, .completeFileProtection])
            var url = fileURL
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
            snapshot = next
            return true
        } catch {
            message = "Couldn’t save on this device. Free some storage or unlock your device, then try again."
            logger.error("Nutrition save failed; reason=local_storage")
            return false
        }
    }

    static func newID() -> String { UUID().uuidString.lowercased() }
}

enum NutritionTime {
    static func calendar(_ timezone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timezone) ?? .current
        return calendar
    }

    static func clock(_ timestamp: String, timezone: String) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened)
        style.timeZone = calendar(timezone).timeZone
        return JournalCoding.instant(timestamp).formatted(style)
    }

    /// The clock time of `date` moved to another day in the same time zone.
    static func sameTime(as date: Date, on day: String, timezone: String) -> Date {
        let calendar = calendar(timezone)
        var parts = JournalDay.utcCalendar.dateComponents([.year, .month, .day], from: JournalDay.date(day))
        let time = calendar.dateComponents([.hour, .minute], from: date)
        parts.hour = time.hour
        parts.minute = time.minute
        return calendar.date(from: parts) ?? date
    }
}
