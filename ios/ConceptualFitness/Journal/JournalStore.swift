import Foundation
import OSLog
import SwiftUI

@MainActor
final class JournalStore: ObservableObject {
    private struct Derived {
        var index: JournalDayIndex?
        var streak: (today: String, onboardedAt: Date?, summary: JournalStreakSummary)?
        var sections: [String: JournalDailySections] = [:]
        var answers: [String: [String: JournalEntryData]] = [:]
    }

    @Published private(set) var snapshot = JournalSnapshot() {
        didSet {
            derived = Derived()
            snapshotRevision += 1
        }
    }
    @Published private(set) var isSyncing = false
    @Published private(set) var hasSettled = false
    @Published private(set) var message: String?
    @Published private(set) var storageBlocked = false
    private let authStore: AuthStore
    private let fileURL: URL
    private let logger = Logger(subsystem: "ConceptualFitness", category: "Journal")
    private var worker: Task<Void, Never>?
    private var syncAgain = false
    private var isActive = true
    private var lastSyncFailed = false
    private var derived = Derived()
    private var snapshotRevision = 0
    private let dataEpoch: Int
    private let perform: @MainActor (URLRequest) async throws -> Data

    init(authStore: AuthStore, userID: String, fileURL: URL? = nil,
         perform: (@MainActor (URLRequest) async throws -> Data)? = nil) {
        self.authStore = authStore
        self.perform = perform ?? { try await authStore.authenticatedData(for: $0) }
        dataEpoch = authStore.localDataEpoch
        self.fileURL = fileURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Journal", isDirectory: true).appendingPathComponent("\(userID).json")
        restore()
    }

    var pendingCount: Int {
        snapshot.entries.filter(\.pending).count + snapshot.preferences.filter(\.pending).count
            + snapshot.completions.filter(\.pending).count
    }
    var timezone: String? { snapshot.timezone }
    private var syncableEntries: [JournalEntryData] {
        let sensitive = Set(snapshot.catalogue?.categories.filter(\.requiresOptIn).map(\.id) ?? [])
        return snapshot.entries.filter { entry in
            guard entry.pending else { return false }
            if entry.deleted { return true }
            guard let item = snapshot.catalogue?.behaviours.first(where: { $0.id == entry.behaviourId }) else { return false }
            return !sensitive.contains(item.categoryId) || enabled("opt_in:\(item.categoryId)")
        }
    }
    var needsRetry: Bool {
        lastSyncFailed || snapshot.catalogue == nil || !syncableEntries.isEmpty
            || snapshot.preferences.contains(where: \.pending)
            || snapshot.completions.contains(where: \.pending)
    }
    var today: String { JournalCoding.day(Date(), timezone: timezone ?? "UTC") }
    func enabled(_ key: String) -> Bool { snapshot.preferences.first { $0.key == key }?.value == true }
    func entry(_ behaviour: String, day: String) -> JournalEntryData? {
        if let answers = derived.answers[day] { return answers[behaviour] }
        let answers = Dictionary(snapshot.entries.lazy.filter { $0.journalDate == day && !$0.deleted }
            .map { ($0.behaviourId, $0) }) { first, _ in first }
        derived.answers[day] = answers
        return answers[behaviour]
    }

    var dayIndex: JournalDayIndex {
        let today = today
        if let index = derived.index, index.today == today { return index }
        let index = JournalDayIndex(snapshot, today: today)
        derived.index = index
        return index
    }

    func streakSummary(onboardedAt: Date?) -> JournalStreakSummary {
        let index = dayIndex
        if let known = derived.streak, known.today == index.today, known.onboardedAt == onboardedAt { return known.summary }
        let summary = JournalStreakSummary(snapshot, today: index.today, onboardedAt: onboardedAt, index: index)
        derived.streak = (index.today, onboardedAt, summary)
        return summary
    }

    func sections(day: String) -> JournalDailySections {
        if let sections = derived.sections[day] { return sections }
        let sections = JournalDailyList.sections(snapshot, day: day)
        derived.sections[day] = sections
        return sections
    }

    func save(_ response: JournalResponseData) -> Bool {
        var next = snapshot
        let entry = JournalEntryData(journalDate: response.journalDate, behaviourId: response.behaviourId,
                                     editedAt: nextStamp(), mutationId: UUID().uuidString.lowercased(),
                                     deleted: false, response: response, pending: true)
        next.replaceEntry(with: entry)
        withdrawCompletionIfNeeded(response.journalDate, in: &next)
        guard persist(next) else { return false }
        scheduleSync()
        return true
    }

    @discardableResult
    func delete(_ behaviour: String, day: String) -> Bool {
        var next = snapshot
        let entry = JournalEntryData(journalDate: day, behaviourId: behaviour, editedAt: nextStamp(),
                                     mutationId: UUID().uuidString.lowercased(), deleted: true,
                                     response: nil, pending: true)
        next.replaceEntry(with: entry)
        withdrawCompletionIfNeeded(day, in: &next)
        guard persist(next) else { return false }
        scheduleSync()
        return true
    }

    @discardableResult
    func complete(day: String) -> Bool {
        guard JournalDailyList.reachedTarget(JournalDailyList.loggedCount(snapshot, day: day)) else { return false }
        var next = snapshot
        let stamp = nextStamp()
        let existing = snapshot.completions.first { $0.journalDate == day }
        next.completions.removeAll { $0.journalDate == day }
        next.completions.append(JournalCompletionData(
            journalDate: day, completed: true, firstCompletedAt: existing?.firstCompletedAt ?? stamp,
            timezone: existing?.timezone ?? timezone ?? "UTC", editedAt: stamp,
            mutationId: UUID().uuidString.lowercased(), pending: true))
        guard persist(next) else { return false }
        scheduleSync()
        return true
    }

    func completion(day: String) -> JournalCompletionData? {
        snapshot.completions.first { $0.journalDate == day }
    }

    private func withdrawCompletionIfNeeded(_ day: String, in next: inout JournalSnapshot) {
        guard let index = next.completions.firstIndex(where: { $0.journalDate == day && $0.completed }),
              !JournalDailyList.reachedTarget(JournalDailyList.loggedCount(next, day: day)) else { return }
        next.completions[index].completed = false
        next.completions[index].editedAt = nextStamp()
        next.completions[index].mutationId = UUID().uuidString.lowercased()
        next.completions[index].pending = true
    }

    func set(_ key: String, value: Bool) {
        var next = snapshot
        next.preferences.removeAll { $0.key == key }
        next.preferences.append(JournalSettingData(key: key, value: value, editedAt: nextStamp(),
                                                   mutationId: UUID().uuidString.lowercased(), pending: true))
        if persist(next) { scheduleSync() }
    }

    func isPinned(_ behaviour: JournalBehaviourData) -> Bool {
        JournalDailyList.isPinned(behaviour, in: snapshot)
    }

    @discardableResult
    func answer(_ behaviour: JournalBehaviourData, day: String, answer: JournalAnswerData?,
                details: [String: JournalAnswerData] = [:], missingReason: String? = nil) -> Bool {
        save(.updating(entry(behaviour.id, day: day)?.response, behaviourId: behaviour.id, day: day,
                       catalogueVersion: snapshot.catalogue?.version ?? 1, timezone: timezone ?? "UTC",
                       answer: answer, details: details, missingReason: missingReason))
    }

    func setCategory(_ category: String, enabled: Bool) {
        set("opt_in:\(category)", value: enabled)
    }

    func restore() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            snapshot = try JournalFile.decode(Data(contentsOf: fileURL))
            storageBlocked = false
            message = nil
        } catch {
            storageBlocked = true
            message = "The saved journal couldn’t open. Unlock your device and retry. Your saved file has been preserved."
            logger.error("Journal restore failed; reason=local_storage")
        }
    }

    func synchronize() async {
        guard isActive, authStore.localDataEpoch == dataEpoch else { return }
        if storageBlocked { restore() }
        guard !storageBlocked else { return }
        guard !isSyncing else { syncAgain = true; return }
        isSyncing = true
        defer {
            isSyncing = false
            if !hasSettled { hasSettled = true }
        }
        do {
            if snapshot.catalogue == nil { try await downloadCatalogue() }
            repeat {
                syncAgain = false
                try await pullChanges()
                let pendingEntries = Array(syncableEntries.prefix(100))
                let pendingSettings = Array(snapshot.preferences.filter(\.pending).prefix(100))
                let pendingCompletions = Array(snapshot.completions.filter(\.pending).prefix(100))
                if !pendingEntries.isEmpty || !pendingSettings.isEmpty || !pendingCompletions.isEmpty {
                    let receipt: JournalReceipt = try await send(JournalPush(
                        entries: pendingEntries.map(JournalEntryWrite.init),
                        preferences: pendingSettings.map(JournalSettingWrite.init),
                        completions: pendingCompletions.map(JournalCompletionWrite.init)))
                    guard await persist(applying: { $0.merge(receipt.acknowledgements) }) else { return }
                    try await pullChanges()
                }
            } while syncAgain || !syncableEntries.isEmpty || snapshot.preferences.contains(where: \.pending)
                || snapshot.completions.contains(where: \.pending)
            lastSyncFailed = false
            let status = pendingCount > 0 ? "Private changes are saved on this device. Enable their categories to sync them, or delete the responses." : nil
            if message != status { message = status }
        } catch is CancellationError {
        } catch {
            let status = (error as? HTTPResponseError)?.statusCode ?? 0
            if status == 422 { try? await pullChanges() }
            lastSyncFailed = true
            message = Self.failureMessage(for: error)
            logger.error("Journal sync failed; status=\(status); reason=request_failure")
        }
    }

    static func failureMessage(for error: Error) -> String {
        let response = error as? HTTPResponseError
        if response?.code == "clock_ahead" {
            return "Your device clock is ahead, so changes can’t sync. Set the date and time automatically in Settings. Saved entries stay on this device."
        }
        return response?.statusCode == 422
            ? "Some saved changes need attention. Check private category access and answer limits, then retry."
            : "Journal is offline. Saved entries stay on this device and will retry when you reconnect."
    }

    private func pullChanges() async throws {
        var hasMore = true
        while hasMore {
            try Task.checkCancellation()
            let page: JournalPage = try await get("/journal/changes?after=\(snapshot.cursor)")
            hasMore = page.hasMore
            if let version = page.catalogueVersion, version > snapshot.catalogue?.version ?? 0 {
                try await downloadCatalogue(version: version)
            }
            guard !page.changes.isEmpty || page.cursor != snapshot.cursor || page.timezone != snapshot.timezone
                    || page.goals != snapshot.goals || page.analysisRevision != snapshot.analysisRevision
            else { continue }
            let isPersisted = await persist { next in
                next.merge(page.changes)
                next.cursor = page.cursor
                next.timezone = page.timezone
                next.goals = page.goals
                next.analysisRevision = page.analysisRevision
            }
            guard isPersisted else { throw CancellationError() }
        }
    }

    private func downloadCatalogue(version: Int? = nil) async throws {
        let catalogue: JournalCatalogueData = try await get(
            "/journal/catalogue" + (version.map { "?version=\($0)" } ?? ""))
        guard await persist(applying: { $0.catalogue = catalogue }) else { throw CancellationError() }
    }

    func stop() {
        isActive = false
        worker?.cancel()
    }

    static func pendingExport(userID: String) throws -> JournalPush {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Journal", isDirectory: true).appendingPathComponent("\(userID).json")
        guard FileManager.default.fileExists(atPath: url.path) else { return JournalPush(entries: [], preferences: []) }
        let snapshot = try JournalFile.decode(Data(contentsOf: url))
        return JournalPush(entries: snapshot.entries.filter(\.pending).map(JournalEntryWrite.init),
                           preferences: snapshot.preferences.filter(\.pending).map(JournalSettingWrite.init),
                           completions: snapshot.completions.filter(\.pending).map(JournalCompletionWrite.init))
    }

    private func nextStamp() -> String {
        var latest = Date.distantPast
        for entry in snapshot.entries { latest = max(latest, JournalCoding.instant(entry.editedAt)) }
        for setting in snapshot.preferences { latest = max(latest, JournalCoding.instant(setting.editedAt)) }
        for completion in snapshot.completions { latest = max(latest, JournalCoding.instant(completion.editedAt)) }
        return JournalCoding.timestamp(max(Date(), latest.addingTimeInterval(0.001)))
    }

    private func scheduleSync() {
        if isSyncing { syncAgain = true; return }
        worker?.cancel()
        worker = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            await self?.synchronize()
        }
    }

    private func persist(applying change: @escaping @Sendable (inout JournalSnapshot) -> Void) async -> Bool {
        while true {
            let revision = snapshotRevision
            let (next, encoded) = await Self.prepare(snapshot, applying: change)
            if revision == snapshotRevision { return persist(next, encoded: encoded) }
        }
    }

    @concurrent private static func prepare(
        _ snapshot: JournalSnapshot, applying change: @Sendable (inout JournalSnapshot) -> Void
    ) async -> (JournalSnapshot, Result<Data, Error>) {
        var next = snapshot
        change(&next)
        return (next, Result { try JournalFile.encode(next) })
    }

    private func persist(_ next: JournalSnapshot, encoded: Result<Data, Error>? = nil) -> Bool {
        guard !storageBlocked, isActive, authStore.localDataEpoch == dataEpoch else { return false }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoded?.get() ?? JournalFile.encode(next)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
            var url = fileURL
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
            snapshot = next
            return true
        } catch {
            message = "Couldn’t save on this device. Free some storage or unlock your device, then retry before leaving this screen."
            logger.error("Journal save failed; reason=local_storage")
            return false
        }
    }

    private func get<Response: Decodable & Sendable>(_ path: String) async throws -> Response {
        let request = URLRequest(url: URL(string: path, relativeTo: authStore.baseURL)!.absoluteURL)
        let data = try await perform(request)
        return try await JournalCoding.decodeInBackground(Response.self, from: data)
    }

    private func send(_ body: JournalPush) async throws -> JournalReceipt {
        var request = URLRequest(url: authStore.baseURL.appendingPathComponent("journal/sync"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JournalCoding.encoder().encode(body)
        let data = try await perform(request)
        return try await JournalCoding.decodeInBackground(JournalReceipt.self, from: data)
    }
}
