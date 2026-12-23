import Combine
import XCTest
@testable import ConceptualFitness

@MainActor
final class OnDemandFrameworkTests: XCTestCase {
    func testSignInServicesLoadWhenTheyAreNeeded() async throws {
        let loaded = await SignInServices.load().value
        let services = try XCTUnwrap(loaded)
        XCTAssertGreaterThan(services.appleButton(cornerRadius: 25) {}.intrinsicContentSize.height, 0)
    }

    func testTheDeviceModelsLoadWhenTheyAreNeeded() async {
        let replicas = await DeviceReplicas.load().value
        XCTAssertNotNil(replicas)
    }

    func testErrorsFromTheFrameworkKeepTheirMeaning() {
        XCTAssertNil(AuthStore.sensitiveActionMessage(for: SignInServicesFailure.cancelled.error, fallback: "Failed"))
        XCTAssertTrue(AuthStore.signInFailureMessage(for: SignInServicesFailure.appleUnavailable.error, provider: .apple)
            .contains("Apple Account in Settings"))
        XCTAssertNil(SignInServicesFailure(URLError(.cancelled)))
    }
}

extension AuthStore {
    static var signedOut: AuthStore { AuthStore(keychain: KeychainStore(service: "com.conceptualfitness.tests.signed-out")) }
}

final class AuthTests: XCTestCase {
    func testSessionDecodesASignedInUserWithoutAHealthConnection() throws {
        let json = """
        {
          "user": {"id": "user-1", "email": "person@example.com", "first_name": null, "last_name": null},
          "health_connection": {
            "provider": null, "status": "disconnected",
            "connected_at": null, "last_sync_at": null, "last_error": null
          },
          "profile": {"onboarding_completed_at": null, "weather_enabled": false}
        }
        """
        let session = try JSONDecoder().decode(AuthMeResponse.self, from: Data(json.utf8)).session

        XCTAssertNil(session.healthConnection.provider)
        XCTAssertEqual(session.healthConnection.status, .disconnected)
    }

    func testSessionDecodesAConnectedFitbit() throws {
        let json = """
        {
          "user": {"id": "user-1", "email": null, "first_name": "Aryan", "last_name": null},
          "health_connection": {
            "provider": "google_health", "status": "connected",
            "connected_at": "2026-11-09T08:00:00Z", "last_sync_at": null, "last_error": null
          },
          "profile": {"onboarding_completed_at": null, "weather_enabled": true}
        }
        """
        let session = try JSONDecoder().decode(AuthMeResponse.self, from: Data(json.utf8)).session

        XCTAssertEqual(session.healthConnection.provider, "google_health")
        XCTAssertEqual(session.healthConnection.status, .connected)
    }

    func testConnectedCallbacksReportNoError() {
        XCTAssertNil(AuthStore.healthConnectionOutcome(from: URL(string: "healthapp://auth/callback?status=health_connected")!))
        XCTAssertNil(AuthStore.healthConnectionOutcome(from: URL(string: "healthapp://auth/callback?status=health_connected_queued")!))
    }

    func testHealthAccountInUseExplainsTheConflict() throws {
        let message = try XCTUnwrap(AuthStore.healthConnectionOutcome(
            from: URL(string: "healthapp://auth/callback?status=error&reason=health_account_in_use")!
        ))

        XCTAssertTrue(message.contains("already connected to a different"))
    }

    func testOtherCallbackErrorsOfferARetry() {
        XCTAssertEqual(
            AuthStore.healthConnectionOutcome(from: URL(string: "healthapp://auth/callback?status=error&reason=oauth_failed")!),
            "Fitbit wasn’t connected. You can try again."
        )
    }

    func testSessionDecodesTheSignInProvider() throws {
        let json = """
        {
          "user": {"id": "user-1", "sign_in_provider": "apple", "email": null, "first_name": null, "last_name": null},
          "health_connection": {
            "provider": null, "status": "disconnected",
            "connected_at": null, "last_sync_at": null, "last_error": null
          },
          "profile": {"onboarding_completed_at": null, "weather_enabled": false}
        }
        """
        let session = try JSONDecoder().decode(AuthMeResponse.self, from: Data(json.utf8)).session

        XCTAssertEqual(session.user.signInProvider, .apple)
    }

    func testCachedSessionsFromBeforeAppleSignInStillDecode() throws {
        let json = """
        {
          "user": {"id": "user-1", "email": null, "first_name": null, "last_name": null},
          "health_connection": {
            "provider": null, "status": "disconnected",
            "connected_at": null, "last_sync_at": null, "last_error": null
          },
          "profile": {"onboarding_completed_at": null, "weather_enabled": false}
        }
        """

        XCTAssertNil(try JSONDecoder().decode(AuthSession.self, from: Data(json.utf8)).user.signInProvider)
    }

    func testNonceIsHashedForApple() {
        XCTAssertEqual(
            AuthStore.sha256Hex("abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    func testRecoveryGrantNeedsAnAuthorizedRecoveryResponse() throws {
        let authorized = AppleCompletionResponse(status: "authorized", code: nil, grant: "grant-1", purpose: "recover_deletion")
        let signedIn = AppleCompletionResponse(status: "signed_in", code: "code-1", grant: nil, purpose: nil)

        XCTAssertEqual(try AuthStore.recoveryGrant(from: authorized), "grant-1")
        XCTAssertThrowsError(try AuthStore.recoveryGrant(from: signedIn))
    }

    func testGoogleAccountInUseIsExplainedOnSignIn() {
        let message = AuthStore.signInFailureMessage(
            for: SignInRefusal(reason: "google_account_in_use"),
            provider: .google
        )

        XCTAssertTrue(message.contains("can’t be used to sign in"))
    }

    func testPendingDeletionIsExplainedOnAppleSignIn() {
        let message = AuthStore.signInFailureMessage(
            for: HTTPResponseError(statusCode: 403, code: "account_pending_deletion"),
            provider: .apple
        )

        XCTAssertTrue(message.contains("scheduled for deletion"))
    }

    func testCallbackReasonIsOnlyReadFromErrors() {
        XCTAssertNil(AuthStore.callbackReason(from: URL(string: "healthapp://auth/callback?status=signed_in&code=abc")!))
        XCTAssertEqual(
            AuthStore.callbackReason(from: URL(string: "healthapp://auth/callback?status=error&reason=google_account_in_use")!),
            "google_account_in_use"
        )
    }

    func testGoogleAccountInUseExplainsTheFitbitConflict() throws {
        let message = try XCTUnwrap(AuthStore.healthConnectionOutcome(
            from: URL(string: "healthapp://auth/callback?status=error&reason=google_account_in_use")!
        ))

        XCTAssertTrue(message.contains("signs in to a different"))
    }
}

@MainActor
final class OptimisticStartTests: XCTestCase {
    private let baseURL = URL(string: "http://auth.test")!
    private let keychain = MemoryKeychain()

    override func setUp() async throws {
        keychain.clearTokens()
        AuthStubProtocol.reset()
        ResponseCache.shared.removeAll()
    }

    override func tearDown() async throws {
        keychain.clearTokens()
        ResponseCache.shared.removeAll()
    }

    func testAnOnboardedCachedSessionStartsAuthenticated() {
        seed()

        XCTAssertEqual(makeStore().state, .authenticated(.preview))
        XCTAssertEqual(AuthStubProtocol.count("/auth/refresh"), 0)
    }

    func testStartWaitsForVerificationWithoutATokenOrFinishedOnboarding() {
        keychain.cacheSession(.preview, baseURL: baseURL)
        XCTAssertEqual(makeStore().state, .checking)

        keychain.refreshToken = "refresh-1"
        keychain.cacheSession(AuthSession(
            user: AuthSession.preview.user,
            healthConnection: AuthSession.preview.healthConnection,
            profile: AuthProfileStatus(onboardingCompletedAt: nil, weatherEnabled: true)
        ), baseURL: baseURL)
        XCTAssertEqual(makeStore().state, .checking)
    }

    func testAScheduledDeletionIsNotStartedOptimistically() async {
        seed()
        let key = "accountDeletion.scheduledFor"
        let deadline = Date(timeIntervalSinceNow: 3600)
        UserDefaults.standard.set(deadline, forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = makeStore()

        XCTAssertEqual(store.state, .checking)
        await store.bootstrap()
        XCTAssertEqual(store.state, .deletionScheduled(deadline, nil))
    }

    func testVerifyingTheSameSessionDoesNotPublishAgain() async {
        seed()
        let store = makeStore()
        var published = 0
        let observation = store.objectWillChange.sink { published += 1 }

        await store.bootstrap()

        XCTAssertEqual(store.state, .authenticated(.preview))
        XCTAssertEqual(published, 0)
        XCTAssertEqual(keychain.refreshToken, "refresh-2")
        observation.cancel()
    }

    func testARejectedRefreshSignsOutAndClearsTheCache() async {
        for status in [401, 403] {
            seed()
            ResponseCache.shared.store(Data("1".utf8), decoded: 1, for: "/profile", userID: "preview")
            AuthStubProtocol.respond(to: "/auth/refresh", status: status, body: "{}")
            let store = makeStore()

            await store.bootstrap()

            XCTAssertEqual(store.state, .signedOut)
            XCTAssertNil(keychain.refreshToken)
            XCTAssertNil(keychain.cachedSession(baseURL: baseURL))
            let cached: Int? = ResponseCache.shared.value(for: "/profile", userID: "preview")
            XCTAssertNil(cached)
        }
    }

    func testOfflineKeepsTheSession() async {
        seed()
        AuthStubProtocol.fail("/auth/refresh")
        let store = makeStore()

        await store.bootstrap()

        XCTAssertEqual(store.state, .authenticated(.preview))
        XCTAssertEqual(keychain.refreshToken, "refresh-1")
    }

    func testABrokenServerKeepsTheSession() async {
        for status in [500, 503] {
            seed()
            AuthStubProtocol.respond(to: "/auth/refresh", status: status, body: "{}")
            let store = makeStore()

            await store.bootstrap()

            XCTAssertEqual(store.state, .authenticated(.preview))
            XCTAssertEqual(keychain.refreshToken, "refresh-1")
        }
    }

    func testANameSavedDuringVerificationIsKept() async throws {
        seed()
        AuthStubProtocol.respond(to: "/auth/me", status: 200, body: try encoded(.preview), delay: 0.4)
        let renamed = AuthSession(
            user: AuthUser(id: "preview", email: "preview@example.com", firstName: "Renamed", lastName: nil),
            healthConnection: AuthSession.preview.healthConnection,
            profile: AuthSession.preview.profile
        )
        AuthStubProtocol.respond(to: "PATCH /auth/me", status: 200, body: try encoded(renamed))
        let store = makeStore()

        async let verification: Void = store.bootstrap()
        for _ in 0..<400 where AuthStubProtocol.count("/auth/me") == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try await store.updateName(firstName: "Renamed", lastName: nil)
        await verification

        XCTAssertEqual(store.state, .authenticated(renamed))
        XCTAssertEqual(keychain.cachedSession(baseURL: baseURL), renamed)
    }

    func testRequestsDuringVerificationShareOneRefresh() async throws {
        seed()
        let store = makeStore()
        let url = baseURL.appending(path: "/data")

        async let verification: Void = store.bootstrap()
        try await withThrowingTaskGroup(of: Data.self) { group in
            for _ in 0..<12 {
                group.addTask { try await store.authenticatedData(for: url) }
            }
            for try await data in group {
                XCTAssertEqual(data, Data("{}".utf8))
            }
        }
        await verification
        _ = try await store.authenticatedData(for: url)

        XCTAssertEqual(AuthStubProtocol.count("/auth/refresh"), 1)
        XCTAssertEqual(AuthStubProtocol.count("/auth/me"), 1)
        XCTAssertEqual(AuthStubProtocol.authorizations("/data"), Array(repeating: "Bearer access-2", count: 13))
    }

    func testSigningOutDuringVerificationStaysSignedOut() async {
        seed()
        let store = makeStore()

        async let verification: Void = store.bootstrap()
        await Task.yield()
        await store.signOut()
        await verification

        XCTAssertEqual(store.state, .signedOut)
        XCTAssertNil(keychain.refreshToken)
        XCTAssertNil(keychain.cachedSession(baseURL: baseURL))
    }

    private func seed() {
        keychain.refreshToken = "refresh-1"
        keychain.cacheSession(.preview, baseURL: baseURL)
        AuthStubProtocol.respond(
            to: "/auth/refresh", status: 200,
            body: #"{"access_token": "access-2", "refresh_token": "refresh-2", "token_type": "bearer", "expires_in": 900}"#
        )
        AuthStubProtocol.respond(to: "/auth/me", status: 200, body: (try? encoded(.preview)) ?? "")
    }

    private func encoded(_ session: AuthSession) throws -> String {
        String(decoding: try JSONEncoder().encode(session), as: UTF8.self)
    }

    private func makeStore() -> AuthStore {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AuthStubProtocol.self]
        return AuthStore(baseURL: baseURL, session: URLSession(configuration: configuration), keychain: keychain)
    }
}

final class MemoryKeychain: KeychainStore {
    private var values: [String: String] = [:]

    override func read(account: String) -> String? { values[account] }
    override func save(_ value: String, account: String) { values[account] = value }
    override func delete(account: String) { values[account] = nil }
}

final class AuthStubProtocol: URLProtocol {
    private struct Stub {
        let status: Int
        let body: String
        var delay = 0.05
    }

    private static let lock = NSLock()
    private static var stubs: [String: Stub?] = [:]
    private static var requests: [URLRequest] = []

    static func reset() {
        lock.withLock {
            stubs = [:]
            requests = []
        }
    }

    static func respond(to path: String, status: Int, body: String, delay: Double = 0.05) {
        lock.withLock { stubs[path] = Stub(status: status, body: body, delay: delay) }
    }

    static func fail(_ path: String) {
        lock.withLock { stubs[path] = .some(nil) }
    }

    static func bodies(_ method: String, _ path: String) -> [[String: Any]] {
        lock.withLock { requests.filter { $0.httpMethod == method && $0.url?.path == path } }.compactMap { request in
            guard let stream = request.httpBodyStream else { return nil }
            stream.open()
            defer { stream.close() }
            return try? JSONSerialization.jsonObject(with: stream) as? [String: Any]
        }
    }

    static func count(_ path: String) -> Int {
        lock.withLock { requests.filter { $0.url?.path == path }.count }
    }

    static func authorizations(_ path: String) -> [String?] {
        lock.withLock {
            requests.filter { $0.url?.path == path }.map { $0.value(forHTTPHeaderField: "Authorization") }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let stub = Self.lock.withLock {
            Self.requests.append(request)
            return Self.stubs["\(request.httpMethod ?? "") \(path)"] ?? Self.stubs[path] ?? Stub(status: 200, body: "{}")
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + (stub?.delay ?? 0.05)) { [self] in
            guard let stub, let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: nil, headerFields: nil)
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(stub.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}
