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
final class AppleHealthImportLimitTests: XCTestCase {
    private let connected = HealthConnectionStatus(
        provider: "apple_health", status: .connected, connectedAt: nil, lastSyncAt: nil
    )
    private var store: AuthStore!
    private var uploads = 0

    override func setUp() async throws {
        AuthStubProtocol.reset()
        let keychain = MemoryKeychain()
        keychain.refreshToken = "refresh-1"
        keychain.cacheSession(.preview, baseURL: URL(string: "http://auth.test")!)
        AuthStubProtocol.respond(
            to: "/auth/refresh", status: 200,
            body: #"{"access_token": "access-2", "refresh_token": "refresh-2", "token_type": "bearer", "expires_in": 900}"#
        )
        store = .stubbed(keychain: keychain)
        XCTAssertNotNil(store.connectedSession)
    }

    private func makeCoordinator(limitedUploads: Int, retryAfter: TimeInterval) -> AppSyncCoordinator {
        AppSyncCoordinator(client: DashboardAPIClient(authStore: store), connection: connected) { _, _ in
            self.uploads += 1
            if self.uploads <= limitedUploads {
                throw HTTPResponseError(statusCode: 429, code: nil, retryAfter: retryAfter)
            }
        }
    }

    func testARefusedRequestSaysWhenToTryAgain() async throws {
        AuthStubProtocol.respond(to: "/limited", status: 429, body: "{}", headers: ["Retry-After": "42"])

        do {
            let _: EmptyResponse = try await store.authenticatedRequest(path: "/limited")
            XCTFail("The request should be refused")
        } catch let error as HTTPResponseError {
            XCTAssertEqual(error.statusCode, 429)
            XCTAssertEqual(error.retryAfter, 42)
        }
    }

    func testTheImportContinuesByItselfAfterEachLimit() async throws {
        let coordinator = makeCoordinator(limitedUploads: 2, retryAfter: 1)

        await coordinator.syncIfNeeded()
        XCTAssertNotNil(coordinator.importResumesAt)
        XCTAssertNil(coordinator.failureMessage)
        XCTAssertNil(coordinator.lastSyncAt)

        for _ in 0..<100 where coordinator.lastSyncAt == nil { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(uploads, 3)
        XCTAssertNotNil(coordinator.lastSyncAt)
        XCTAssertNil(coordinator.importResumesAt)
    }

    func testRefreshingDuringTheWaitReturnsWithoutUploading() async {
        let coordinator = makeCoordinator(limitedUploads: 1, retryAfter: 600)
        await coordinator.syncIfNeeded()

        await coordinator.syncIfNeeded()

        XCTAssertEqual(uploads, 1)
        XCTAssertNotNil(coordinator.importResumesAt)
    }

    func testDisconnectingStopsTheWait() async throws {
        let coordinator = makeCoordinator(limitedUploads: 1, retryAfter: 1)
        await coordinator.syncIfNeeded()

        coordinator.updateConnection(HealthConnectionStatus(
            provider: "apple_health", status: .disconnected, connectedAt: nil, lastSyncAt: nil
        ))

        XCTAssertNil(coordinator.importResumesAt)
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(uploads, 1)
    }
}

@MainActor
final class CachedDashboardTests: XCTestCase {
    private let client = DashboardAPIClient(userID: "cached-dashboard")
    private let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!

    override func setUp() async throws { ResponseCache.shared.removeAll() }
    override func tearDown() async throws { ResponseCache.shared.removeAll() }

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
