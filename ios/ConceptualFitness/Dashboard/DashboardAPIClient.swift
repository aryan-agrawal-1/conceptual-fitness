import Foundation

enum Backend {
    static let url: URL = {
        #if DEBUG
        if let testURL = ProcessInfo.processInfo.environment["FITNESS_TEST_API_URL"].flatMap(URL.init(string:)) {
            return testURL
        }
        #endif
        return URL(string: "http://127.0.0.1:8000")!
    }()
}

struct DashboardAPIClient {
    var baseURL: URL = Backend.url
    var session: URLSession = .shared
    var authStore: AuthStore?
    var userID: String?

    func loadDashboard(now: Date = Date(), calendar: Calendar = .current) async throws -> DashboardDisplayBundle {
        let today = try await loadDashboard(for: now)
        if shouldUseYesterdayFallback(now: now, calendar: calendar, bundle: today) {
            let yesterday = calendar.date(byAdding: .day, value: -1, to: now) ?? now
            return DashboardDisplayBundle(
                bundle: try await loadDashboard(for: yesterday),
                dateContext: .yesterday
            )
        }
        return DashboardDisplayBundle(bundle: today, dateContext: .today)
    }

    func syncCurrent() async throws -> CurrentSyncResponse {
        try await request("/sync/current", method: "POST")
    }

    func currentSyncStatus() async throws -> CurrentSyncStatus {
        try await fetch("/sync/current/status")
    }

    func retryHistoricalBackfill(source: String? = nil) async throws -> QueuedSyncResponse {
        let query = source.map { "?data_type=\($0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0)" } ?? ""
        return try await request("/sync/current/historical-backfill/retry\(query)", method: "POST")
    }

    func loadStrainDetail(date: Date = Date(), timeframe: StrainTimeframe) async throws -> StrainDetail {
        try await fetch(Self.detailPath(.strain, date: date, timeframe: timeframe))
    }

    func loadReadinessDetail(date: Date = Date(), timeframe: ScoreTimeframe) async throws -> ReadinessDetail {
        try await fetch(Self.detailPath(.readiness, date: date, timeframe: timeframe))
    }

    func loadSleepDetail(date: Date = Date(), timeframe: ScoreTimeframe) async throws -> SleepDetail {
        try await fetch(Self.detailPath(.sleep, date: date, timeframe: timeframe))
    }

    func loadHRVDetail(date: Date = Date(), timeframe: ScoreTimeframe) async throws -> HRVDetail {
        try await fetch(Self.detailPath(.heartRateVariability, date: date, timeframe: timeframe))
    }

    func loadRestingHeartRateDetail(date: Date = Date(), timeframe: ScoreTimeframe) async throws -> RestingHeartRateDetail {
        try await fetch(Self.detailPath(.restingHeartRate, date: date, timeframe: timeframe))
    }

    func loadSkinTemperatureVariationDetail(date: Date = Date(), timeframe: ScoreTimeframe) async throws -> SkinTemperatureVariationDetail {
        try await fetch(Self.detailPath(.skinTemperatureVariation, date: date, timeframe: timeframe))
    }

    func loadOxygenSaturationDetail(date: Date = Date(), timeframe: ScoreTimeframe) async throws -> OxygenSaturationDetail {
        try await fetch(Self.detailPath(.oxygenSaturation, date: date, timeframe: timeframe))
    }

    func loadRespiratoryRateDetail(date: Date = Date(), timeframe: ScoreTimeframe) async throws -> RespiratoryRateDetail {
        try await fetch(Self.detailPath(.respiratoryRate, date: date, timeframe: timeframe))
    }

    func loadVO2MaxDetail(date: Date = Date(), timeframe: ScoreTimeframe) async throws -> VO2MaxMetricDetail {
        try await fetch(Self.detailPath(.vo2Max, date: date, timeframe: timeframe))
    }

    func loadHeartRateDetail(date: Date = Date(), timeframe: ScoreTimeframe) async throws -> HeartRateDetail {
        try await fetch(Self.detailPath(.heartRate, date: date, timeframe: timeframe))
    }

    func loadStepsDetail(date: Date = Date(), timeframe: ScoreTimeframe) async throws -> StepsDetail {
        try await fetch(Self.detailPath(.steps, date: date, timeframe: timeframe))
    }

    func loadCaloriesBurnedDetail(date: Date = Date(), timeframe: ScoreTimeframe) async throws -> CaloriesBurnedDetail {
        try await fetch(Self.detailPath(.totalCalories, date: date, timeframe: timeframe))
    }

    func loadDistanceDetail(date: Date = Date(), timeframe: ScoreTimeframe) async throws -> DistanceDetail {
        try await fetch(Self.detailPath(.distance, date: date, timeframe: timeframe))
    }

    func loadWorkoutDetail(id: String) async throws -> WorkoutDetail {
        try await fetch("/workouts/\(id)")
    }

    @MainActor
    func cachedDetail<Detail: Decodable>(
        _ resource: DetailResource,
        date: Date,
        timeframe: ScoreTimeframe
    ) -> Detail? {
        cached(Self.detailPath(resource, date: date, timeframe: timeframe))
    }

    @MainActor
    func cachedWorkoutDetail(id: String) -> WorkoutDetail? {
        cached("/workouts/\(id)")
    }

    @MainActor
    func cachedDashboard(now: Date = Date(), calendar: Calendar = .current) -> DashboardDisplayBundle? {
        let today: DashboardBundle? = cached(Self.dashboardPath(for: now))
        if let today, !shouldUseYesterdayFallback(now: now, calendar: calendar, bundle: today) {
            return DashboardDisplayBundle(bundle: today, dateContext: .today)
        }
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now) ?? now
        guard let bundle: DashboardBundle = cached(Self.dashboardPath(for: yesterday)) else { return nil }
        return DashboardDisplayBundle(bundle: bundle, dateContext: .yesterday)
    }

    @MainActor
    private func cached<Value: Decodable>(_ path: String) -> Value? {
        guard let userID else { return nil }
        return ResponseCache.shared.value(for: path, userID: userID)
    }

    private static func detailPath(_ resource: DetailResource, date: Date, timeframe: ScoreTimeframe) -> String {
        "/\(resource.rawValue)/detail?date=\(apiDate.string(from: date))&timeframe=\(timeframe.rawValue)"
    }

    private static func dashboardPath(for date: Date) -> String {
        "/dashboard/bundle?date=\(apiDate.string(from: date))"
    }

    private func loadDashboard(for date: Date) async throws -> DashboardBundle {
        try await fetch(Self.dashboardPath(for: date))
    }

    private func shouldUseYesterdayFallback(
        now: Date,
        calendar: Calendar,
        bundle: DashboardBundle
    ) -> Bool {
        let hour = calendar.component(.hour, from: now)
        guard hour < 4 else { return false }
        return !bundle.hasMeaningfulCurrentRecovery
    }

    private func fetch<T: Decodable>(_ path: String) async throws -> T {
        do {
            let (value, data): (T, Data) = try await response(path, method: "GET")
            await remember(data, decoded: value, for: path)
            return value
        } catch let error as HTTPResponseError where error.statusCode == 404 {
            await forget(path)
            throw error
        }
    }

    @MainActor
    private func forget(_ path: String) {
        guard let userID else { return }
        ResponseCache.shared.remove(path, userID: userID)
    }

    @MainActor
    private func remember<Value: Decodable>(_ data: Data, decoded: Value, for path: String) {
        guard let userID, authStore?.connectedSession?.user.id == userID else { return }
        ResponseCache.shared.store(data, decoded: decoded, for: path, userID: userID)
    }

    private func request<T: Decodable>(_ path: String, method: String) async throws -> T {
        try await response(path, method: method).0
    }

    private func response<T: Decodable>(_ path: String, method: String) async throws -> (T, Data) {
        guard let url = URL(string: path, relativeTo: baseURL)?.absoluteURL else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        if let authStore {
            data = try await authStore.authenticatedData(for: request)
        } else {
            let (rawData, response) = try await session.data(for: request)
            try validate(response: response)
            data = rawData
        }
        return (try JSONDecoder().decode(T.self, from: data), data)
    }

    private func validate(response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
    }

    private static let apiDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}

enum DetailResource: String {
    case strain
    case readiness
    case sleep
    case heartRateVariability = "metrics/heart_rate_variability"
    case restingHeartRate = "metrics/resting_heart_rate"
    case skinTemperatureVariation = "metrics/skin_temperature_variation"
    case oxygenSaturation = "metrics/oxygen_saturation"
    case respiratoryRate = "metrics/respiratory_rate"
    case vo2Max = "metrics/vo2_max"
    case heartRate = "metrics/heart_rate"
    case steps = "metrics/steps"
    case totalCalories = "metrics/total_calories"
    case distance = "metrics/distance"
}

struct DashboardDisplayBundle {
    let bundle: DashboardBundle
    let dateContext: DashboardDateContext
}

enum DashboardDateContext {
    case today
    case yesterday
}

struct CurrentSyncResponse: Decodable {
    let status: CurrentSyncResponseStatus
    let accountID: String?
    let isRunning: Bool?
    let isFresh: Bool?
    let lastSyncAt: String?

    enum CodingKeys: String, CodingKey {
        case status
        case accountID = "account_id"
        case isRunning = "is_running"
        case isFresh = "is_fresh"
        case lastSyncAt = "last_sync_at"
    }
}

enum CurrentSyncResponseStatus: String, Decodable {
    case synced
    case skippedFresh = "skipped_fresh"
    case alreadyRunning = "already_running"
}

struct CurrentSyncStatus: Decodable {
    let accountID: String
    let isRunning: Bool
    let isFresh: Bool
    let lastSyncAt: String?
    let cursors: [DashboardSyncStatus]
    let historicalBackfill: HistoricalBackfillStatus?
    let currentHasFailure: Bool?
    let currentScoresAvailable: Bool?

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case isRunning = "is_running"
        case isFresh = "is_fresh"
        case lastSyncAt = "last_sync_at"
        case cursors
        case historicalBackfill = "historical_backfill"
        case currentHasFailure = "has_failure"
        case currentScoresAvailable = "current_scores_available"
    }

    var hasFailure: Bool {
        currentHasFailure ?? cursors.contains { $0.status == "failed" }
    }
}

struct HistoricalBackfillStatus: Decodable, Equatable {
    let status: String
    let completedSources: Int
    let totalSources: Int
    let rangeStart: String
    let rangeEnd: String
    let calibrationState: String?
    let checkpointAt: String?
    let sources: [HistoricalBackfillSource]
    var coverageState: String? = nil
    var storedFrom: String? = nil
    var storedThrough: String? = nil

    enum CodingKeys: String, CodingKey {
        case status
        case completedSources = "completed_sources"
        case totalSources = "total_sources"
        case rangeStart = "range_start"
        case rangeEnd = "range_end"
        case calibrationState = "calibration_state"
        case coverageState = "coverage_state"
        case storedFrom = "stored_from"
        case storedThrough = "stored_through"
        case checkpointAt = "checkpoint_at"
        case sources

    }
}

struct HistoricalBackfillSource: Decodable, Equatable, Identifiable {
    var id: String { dataType }
    let dataType: String
    let status: String
    let coverageStart: String?
    let coverageEnd: String?
    let pageInProgress: Bool?
    let completedAt: String?

    enum CodingKeys: String, CodingKey {
        case dataType = "data_type"
        case status
        case coverageStart = "coverage_start"
        case coverageEnd = "coverage_end"
        case pageInProgress = "page_in_progress"
        case completedAt = "completed_at"
    }

    var title: String { dataType.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ").capitalized }
}

struct QueuedSyncResponse: Decodable {
    let status: String
}

private extension DashboardBundle {
    var hasMeaningfulCurrentRecovery: Bool {
        snapshot.scores.sleep?.value != nil
            || snapshot.scores.readiness?.value != nil
            || snapshot.metrics?.sleepMinutes != nil
    }
}
