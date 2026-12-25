import XCTest
@testable import ConceptualFitness

final class DataSourceTests: XCTestCase {
    private func connection(_ provider: String?, _ status: HealthConnectionState, lastSync: String? = nil) -> HealthConnectionStatus {
        HealthConnectionStatus(provider: provider, status: status, connectedAt: nil, lastSyncAt: lastSync)
    }

    func testDisconnectedConnectionHasNoActiveDevice() {
        XCTAssertEqual(connection("apple_health", .disconnected).device, .appleWatch)
        XCTAssertNil(connection("apple_health", .disconnected).activeDevice)
        XCTAssertEqual(connection("google_health", .errored).activeDevice, .fitbit)
    }

    func testDeviceDetailsNeverSayHealthKit() {
        XCTAssertFalse(DataSourceDevice.allCases.map(\.detail).joined().contains("HealthKit"))
    }

    func testSwitchCopyNamesBothDevicesAndKeepsHistory() {
        let copy = DeviceSwitchCopy.confirmation(from: .fitbit, to: .appleWatch)

        XCTAssertTrue(copy.hasPrefix("Fitbit imports will stop"))
        XCTAssertTrue(copy.contains("Your history stays."))
        XCTAssertTrue(copy.contains("Apple Watch measures differently"))
        XCTAssertFalse(DeviceSwitchCopy.confirmation(from: .appleWatch, to: .fitbit).contains("access"))
    }

    @MainActor
    func testCoordinatorOnlyHasASourceWhenConnected() {
        let coordinator = AppSyncCoordinator(client: DashboardAPIClient(), connection: connection(nil, .disconnected))
        XCTAssertFalse(coordinator.hasActiveSource)

        coordinator.updateConnection(connection("google_health", .errored))
        XCTAssertFalse(coordinator.hasActiveSource)

        coordinator.updateConnection(connection("apple_health", .connected))
        XCTAssertTrue(coordinator.hasActiveSource)
    }

    @MainActor
    func testSwitchingDeviceResetsSyncState() {
        let coordinator = AppSyncCoordinator(
            client: DashboardAPIClient(),
            connection: connection("google_health", .connected, lastSync: "2026-11-09T08:00:00Z")
        )
        XCTAssertNotNil(coordinator.lastSyncAt)
        let token = coordinator.refreshToken

        coordinator.updateConnection(connection("apple_health", .connected))

        XCTAssertNil(coordinator.lastSyncAt)
        XCTAssertGreaterThan(coordinator.refreshToken, token)
    }
}

@MainActor
final class CachedDashboardTests: XCTestCase {
    private let client = DashboardAPIClient(userID: "cached-dashboard")
    private let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!

    override func setUp() async throws { ResponseCache.shared.removeAll() }
    override func tearDown() async throws { ResponseCache.shared.removeAll() }

    func testNothingSavedShowsNothing() {
        XCTAssertNil(client.cachedDashboard(now: noon))
    }

    func testTheFirstOpenOfTheDayShowsYesterday() throws {
        try save(daysAgo: 1)

        let shown = try XCTUnwrap(client.cachedDashboard(now: noon))
        XCTAssertEqual(shown.dateContext, .yesterday)
        XCTAssertEqual(shown.bundle.snapshot.date, day(1))
    }

    func testTodayWinsOverYesterday() throws {
        try save(daysAgo: 1)
        try save(daysAgo: 0)

        let shown = try XCTUnwrap(client.cachedDashboard(now: noon))
        XCTAssertEqual(shown.dateContext, .today)
        XCTAssertEqual(shown.bundle.snapshot.date, day(0))
    }

    func testOlderDaysAreNotShown() throws {
        try save(daysAgo: 2)

        XCTAssertNil(client.cachedDashboard(now: noon))
    }

    private func day(_ daysAgo: Int) -> String {
        let date = Calendar.current.date(byAdding: .day, value: -daysAgo, to: noon)!
        return JournalCoding.day(date, timezone: TimeZone.current.identifier)
    }

    private func save(daysAgo: Int) throws {
        let data = Data("""
        {"snapshot": {"user_id": "cached-dashboard", "date": "\(day(daysAgo))", "scores": {}},
         "metric_summaries": {}, "recent_workouts": [], "sync_status": []}
        """.utf8)
        ResponseCache.shared.store(
            data, decoded: try JSONDecoder().decode(DashboardBundle.self, from: data),
            for: "/dashboard/bundle?date=\(day(daysAgo))", userID: "cached-dashboard"
        )
    }
}
