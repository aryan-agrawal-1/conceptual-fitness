import BackgroundTasks
import OSLog
import SwiftUI
import UserNotifications

@MainActor
final class AppSyncCoordinator: ObservableObject {
    @Published private(set) var isSyncing = false
    @Published private(set) var refreshToken = 0
    @Published private(set) var lastSyncAt: Date?
    @Published private(set) var failureMessage: String?
    @Published private(set) var history: HistoricalBackfillStatus?
    @Published private(set) var historyError: String?
    @Published private(set) var historyLoaded = false
    @Published private(set) var currentScoresAvailable = false
    @Published private(set) var retryingSource: String?
    @Published private(set) var notifyOnCompletion = false
    @Published private(set) var notificationMessage: String?
    @Published private(set) var connection: HealthConnectionStatus?
    @Published private(set) var appleHealthLooksEmpty = false
    /// Set while the server's upload limit has paused an Apple Health import that continues by itself.
    @Published private(set) var importResumesAt: Date?
    private var importResumeTask: Task<Void, Never>?
    private let uploadAppleHealth: @MainActor (AuthStore, String) async throws -> Void
    private var appleHealthFailedType: String?
    private var accountID: String?
    private var historyRequestRevision = 0
    private let client: DashboardAPIClient
    private var runTask: Task<Void, Never>?
    private let pollIntervalNanoseconds: UInt64 = 5_000_000_000
    private let maxPollAttempts = 120
    private let logger = Logger(subsystem: "ConceptualFitness", category: "Sync")
    private static let accessEndedCode = "google_access_ended"
    private static let unreachableHistory = "Import progress couldn’t update. Check your connection and try again."
    private static let failedRefresh = "Health data refresh failed. Try again."
    private static let unreachableRefresh = "Health data couldn’t refresh. Check your connection and try again."

    #if DEBUG
    static func historyPreview(_ state: HistoryPreviewState) -> AppSyncCoordinator {
        let coordinator = AppSyncCoordinator(client: DashboardAPIClient())
        coordinator.historyLoaded = true
        coordinator.currentScoresAvailable = true
        let complete = state == .complete
        let sources = ["steps", "sleep", "heart-rate"].enumerated().map { index, name in
            HistoricalBackfillSource(
                dataType: name, status: complete || index == 0 ? "succeeded" : "failed",
                coverageStart: "2026-06-14", coverageEnd: complete || index == 0 ? "2026-09-11" : "2026-07-05",
                pageInProgress: !complete && index != 0
            )
        }
        coordinator.history = HistoricalBackfillStatus(
            status: complete ? "complete" : "failed",
            completedSources: complete ? 3 : 1, totalSources: 3,
            rangeStart: "2026-06-14", rangeEnd: "2026-09-11",
            checkpointAt: nil, sources: sources
        )
        return coordinator
    }
    #endif

    func monitorHistory() async {
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            if history?.status == "complete" { return }
            await checkHistory()
        }
    }

    func refresh() async {
        let client = client
        let status = connection?.activeDevice == .fitbit ? Task { try await client.currentSyncStatus() } : nil
        async let history: Void = checkHistory(status: status)
        async let sync: Void = syncIfNeeded(status: status)
        _ = await (history, sync)
    }

    private func publish<Value: Equatable>(
        _ value: Value, to property: ReferenceWritableKeyPath<AppSyncCoordinator, Value>
    ) {
        if self[keyPath: property] != value { self[keyPath: property] = value }
    }

    var hasActiveSource: Bool {
        connection?.connectedDevice != nil
    }

    var googleAccessEnded: Bool { connection?.status == .errored }

    /// Google only says that access has ended when the server asks it for data, so the saved connection is behind.
    private func refreshEndedConnection() async {
        do {
            guard let session = try await client.authStore?.refreshSession() else { return }
            updateConnection(session.healthConnection)
            if !googleAccessEnded { failureMessage = Self.failedRefresh }
        } catch {
            logFailure("Connection request", error)
            failureMessage = Self.unreachableRefresh
        }
    }

    func updateConnection(_ value: HealthConnectionStatus) {
        let changed = value.activeDevice != connection?.activeDevice || value.status != connection?.status
        connection = value
        guard changed else { return }
        cancelImportWait()
        lastSyncAt = DashboardFormatters.parseBackendDateTime(value.lastSyncAt)
        failureMessage = nil
        history = nil
        historyLoaded = false
        refreshToken += 1
    }

    func checkHistory(status sharedStatus: Task<CurrentSyncStatus, Error>? = nil) async {
        if connection?.activeDevice == .appleWatch, let userID = client.authStore?.connectedSession?.user.id {
            let state = AppleHealthState(userID: userID)
            publish(state.progress.backfillStatus(window: state.window(), failedType: appleHealthFailedType), to: \.history)
            publish(true, to: \.historyLoaded)
            publish(nil, to: \.historyError)
            return
        }
        guard connection?.activeDevice == .fitbit else {
            publish(true, to: \.historyLoaded)
            return
        }
        historyRequestRevision += 1
        let revision = historyRequestRevision
        do {
            let status = try await currentStatus(sharedStatus)
            guard !Task.isCancelled, revision == historyRequestRevision else { return }
            let previousCheckpoint = history?.checkpointAt
            accountID = status.accountID
            publish(UserDefaults.standard.bool(forKey: "historyNotify.\(status.accountID)"), to: \.notifyOnCompletion)
            publish(status.currentScoresAvailable ?? false, to: \.currentScoresAvailable)
            publish(status.historicalBackfill, to: \.history)
            publish(true, to: \.historyLoaded)
            publish(nil, to: \.historyError)
            if googleAccessEnded, status.googleAccessEnded == false,
               let session = try? await client.authStore?.refreshSession() {
                updateConnection(session.healthConnection)
            }
            if let checkpoint = history?.checkpointAt, checkpoint != previousCheckpoint {
                refreshToken += 1
            }
            await notifyIfCompletedWhileInactive()
            if UIApplication.shared.applicationState == .active {
                UserDefaults.standard.removeObject(forKey: "historyInactive.\(status.accountID)")
            }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, revision == historyRequestRevision else { return }
            publish(Self.unreachableHistory, to: \.historyError)
            logFailure("Historical progress request", error)
        }
    }

    private func currentStatus(_ shared: Task<CurrentSyncStatus, Error>?) async throws -> CurrentSyncStatus {
        if let shared { return try await shared.value }
        return try await client.currentSyncStatus()
    }

    private func logFailure(_ operation: String, _ error: Error) {
        logger.error("\(operation, privacy: .public) failed: \(String(describing: type(of: error)), privacy: .public)")
    }

    func retryHistory(source: String) async {
        guard retryingSource == nil else { return }
        retryingSource = source
        defer { retryingSource = nil }
        do {
            _ = try await client.retryHistoricalBackfill(source: source)
            await checkHistory()
        } catch let error as HTTPResponseError where error.code == Self.accessEndedCode {
            await refreshEndedConnection()
        } catch {
            historyError = "This source couldn’t restart. Check your connection and try again."
            logFailure("Historical retry", error)
        }
    }

    func setCompletionNotification(_ enabled: Bool) async {
        guard let accountID else { return }
        notificationMessage = nil
        do {
            let allowed = enabled ? try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) : false
            notifyOnCompletion = allowed
            UserDefaults.standard.set(allowed, forKey: "historyNotify.\(accountID)")
            if !allowed {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: "com.conceptualfitness.history")
            }
            if enabled && !allowed { notificationMessage = "Notifications are disabled. You can enable them in Settings." }
        } catch {
            notificationMessage = "Notification permission couldn’t be checked. Try again."
        }
    }

    func scheduleHistoryCheck() {
        guard let accountID, history?.status != "complete" else { return }
        UserDefaults.standard.set(Date(), forKey: "historyInactive.\(accountID)")
        guard notifyOnCompletion else { return }
        let request = BGAppRefreshTaskRequest(identifier: "com.conceptualfitness.history")
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do { try BGTaskScheduler.shared.submit(request) }
        catch { logger.error("Historical background check could not be scheduled") }
    }

    private func notifyIfCompletedWhileInactive() async {
        guard let accountID, notifyOnCompletion, let history, history.status == "complete",
              let inactive = UserDefaults.standard.object(forKey: "historyInactive.\(accountID)") as? Date,
              let completed = DashboardFormatters.parseBackendDateTime(history.checkpointAt),
              completed >= inactive,
              UserDefaults.standard.string(forKey: "historyNotified.\(accountID)") != history.rangeEnd else { return }
        let content = UNMutableNotificationContent()
        content.title = "Import complete"
        content.body = "Your history is ready to view."
        content.sound = .default
        do {
            try await UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: "historyComplete.\(accountID)", content: content, trigger: nil
            ))
            UserDefaults.standard.set(history.rangeEnd, forKey: "historyNotified.\(accountID)")
        } catch {
            logger.error("Historical completion notification could not be scheduled")
        }
    }

    init(
        client: DashboardAPIClient,
        connection: HealthConnectionStatus? = nil,
        uploadAppleHealth: @escaping @MainActor (AuthStore, String) async throws -> Void = {
            try await AppleHealthSync.shared.sync(authStore: $0, userID: $1)
        }
    ) {
        self.client = client
        self.uploadAppleHealth = uploadAppleHealth
        self.connection = connection
        self.lastSyncAt = DashboardFormatters.parseBackendDateTime(connection?.lastSyncAt)
    }

    func updateFromDashboard(_ data: DashboardData) {
        if let date = data.lastSyncAt, date > (lastSyncAt ?? .distantPast) {
            lastSyncAt = date
        }
    }

    func syncIfNeeded(status: Task<CurrentSyncStatus, Error>? = nil) async {
        if let runTask {
            await runTask.value
            return
        }
        if let importResumesAt, importResumesAt > Date() { return }

        let task = Task { [weak self] in
            guard let self else { return }
            await self.performSyncIfNeeded(status: status)
        }
        runTask = task
        await task.value
        runTask = nil
    }

    private func performSyncIfNeeded(status sharedStatus: Task<CurrentSyncStatus, Error>?) async {
        guard hasActiveSource else { return }
        if connection?.activeDevice == .appleWatch {
            await syncAppleHealth()
            return
        }
        isSyncing = true
        failureMessage = nil
        defer { isSyncing = false }

        do {
            let current = try await currentStatus(sharedStatus)
            if apply(lastSyncAt: current.lastSyncAt) {
                refreshToken += 1
            }
            if current.googleAccessEnded == true {
                await refreshEndedConnection()
                return
            }
            if current.isRunning {
                await pollUntilFinished()
                return
            }
            if current.isFresh && !current.hasFailure {
                return
            }
            let response = try await client.syncCurrent()
            apply(lastSyncAt: response.lastSyncAt)
            switch response.status {
            case .synced, .skippedFresh:
                let status = try await client.currentSyncStatus()
                apply(lastSyncAt: status.lastSyncAt)
                refreshToken += 1
                failureMessage = status.hasFailure ? Self.failedRefresh : nil
            case .alreadyRunning:
                await pollUntilFinished()
            }
        } catch let error as URLError where error.code == .timedOut {
            await pollUntilFinished()
        } catch let error as HTTPResponseError where error.code == Self.accessEndedCode {
            await refreshEndedConnection()
        } catch {
            logFailure("Sync request", error)
            failureMessage = Self.unreachableRefresh
        }
    }

    private func syncAppleHealth() async {
        guard let authStore = client.authStore, let session = authStore.connectedSession else { return }
        cancelImportWait()
        isSyncing = true
        failureMessage = nil
        defer { isSyncing = false }
        do {
            try await uploadAppleHealth(authStore, session.user.id)
            appleHealthFailedType = nil
            lastSyncAt = Date()
            refreshToken += 1
        } catch AppleHealthSyncError.notConnected {
            _ = try? await authStore.refreshSession()
        } catch let error as HTTPResponseError where error.statusCode == 429 {
            if connection?.connectedDevice == .appleWatch {
                resumeImport(after: max(error.retryAfter ?? 60, 1))
            }
            refreshToken += 1
        } catch {
            logFailure("Apple Health sync", error)
            failureMessage = "Apple Health data couldn’t upload. Check your connection and try again."
        }
        appleHealthLooksEmpty = AppleHealthState(userID: session.user.id).samplesReceived == 0
        await checkHistory()
    }

    /// Uploaded pages are remembered, so the next sync carries on from the first one the server refused.
    private func resumeImport(after seconds: TimeInterval) {
        logger.info("Apple Health import paused seconds=\(Int(seconds))")
        importResumesAt = Date(timeIntervalSinceNow: seconds)
        importResumeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.importResumesAt = nil
            await self.syncIfNeeded()
        }
    }

    private func cancelImportWait() {
        importResumeTask?.cancel()
        importResumeTask = nil
        importResumesAt = nil
    }

    func profileDidChange() { refreshToken += 1 }

    private func pollUntilFinished() async {
        for _ in 0..<maxPollAttempts {
            try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
            guard !Task.isCancelled else { return }
            do {
                let status = try await client.currentSyncStatus()
                apply(lastSyncAt: status.lastSyncAt)
                if status.googleAccessEnded == true {
                    await refreshEndedConnection()
                    return
                }
                if !status.isRunning {
                    refreshToken += 1
                    failureMessage = status.hasFailure ? Self.failedRefresh : nil
                    return
                }
            } catch {
                logFailure("Sync polling", error)
                failureMessage = Self.unreachableRefresh
                return
            }
        }
        logger.error("Sync polling timed out")
        failureMessage = "Health data is still syncing. Try again to check its progress."
    }

    @discardableResult
    private func apply(lastSyncAt value: String?) -> Bool {
        guard let date = DashboardFormatters.parseBackendDateTime(value), date != lastSyncAt else {
            return false
        }
        lastSyncAt = date
        return true
    }
}
