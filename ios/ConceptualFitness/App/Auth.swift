import CryptoKit
import Foundation
import LocalAuthentication
import SwiftUI
import UserNotifications

@MainActor
final class AuthStore: ObservableObject {
    @Published private(set) var state: AuthState = .checking
    private(set) var localDataEpoch = 0

    let baseURL: URL
    var sensitiveActionDeviceID: String { keychain.deviceID }
    private let session: URLSession
    private let keychain: KeychainStore
    private let signingKeys: DeviceSigningKeyStore
    private let callbackScheme = "healthapp"
    private var accessToken: String?
    private var refreshTask: Task<TokenResponse, Error>?
    private var bootstrapTask: Task<Void, Never>?
    private var credentialRevision = 0
    private var launchRevocationCheck: Task<Bool, Never>?
    private var sessionRequests = 0
    private var latestSessionRequest = 0
    private static let deletionDeadlineKey = "accountDeletion.scheduledFor"
    private static let deletionProviderKey = "accountDeletion.signInProvider"

    var deletionSignInProvider: SignInProvider? {
        UserDefaults.standard.string(forKey: Self.deletionProviderKey).flatMap(SignInProvider.init(rawValue:))
    }

    init(
        baseURL: URL = URL(string: "http://127.0.0.1:8000")!,
        session: URLSession = .shared,
        keychain: KeychainStore = KeychainStore(),
        signingKeys: DeviceSigningKeyStore = DeviceSigningKeyStore()
    ) {
        self.baseURL = baseURL
        self.session = session
        self.keychain = keychain
        self.signingKeys = signingKeys
        #if DEBUG
        if LaunchArguments.contains("-FitnessTestSession") {
            accessToken = ProcessInfo.processInfo.environment["FITNESS_TEST_ACCESS_TOKEN"]
        }
        if let refresh = ProcessInfo.processInfo.environment["DEBUG_REFRESH_TOKEN"],
           let device = ProcessInfo.processInfo.environment["DEBUG_DEVICE_ID"],
           keychain.debugSeed(refreshToken: refresh, deviceID: device) {
            AppleHealthSync.shared.disable()
        }
        #endif
        if UserDefaults.standard.object(forKey: Self.deletionDeadlineKey) == nil,
           keychain.refreshToken != nil,
           let cached = onboardedCachedSession {
            state = .authenticated(cached)
        }
    }

    private var onboardedCachedSession: AuthSession? {
        guard let cached = keychain.cachedSession(baseURL: baseURL),
              cached.profile.onboardingCompletedAt != nil else { return nil }
        return cached
    }

    func bootstrap() async {
        let task = bootstrapTask ?? Task { await verifySession() }
        bootstrapTask = task
        await task.value
    }

    private func verifySession() async {
        if let deadline = UserDefaults.standard.object(forKey: Self.deletionDeadlineKey) as? Date {
            state = .deletionScheduled(deadline, nil)
            return
        }
        guard keychain.refreshToken != nil else {
            state = .signedOut
            return
        }
        let revision = credentialRevision
        if await appleCredentialWasRevokedBeforeLaunch() {
            guard revision == credentialRevision else { return }
            await signOut()
            return
        }
        do {
            try await loadMe()
        } catch {
            guard revision == credentialRevision else { return }
            let status = (error as? HTTPResponseError)?.statusCode
            if status == 401 || status == 403 {
                clearCredentials()
                state = .signedOut
            } else if error is URLError || (status ?? 0) >= 500, let cached = onboardedCachedSession {
                publishAuthenticated(cached)
            } else {
                state = .failed("Your session couldn’t be checked. Reconnect and reopen the app to retry. Your saved journal is preserved.")
            }
        }
    }

    func signIn(with provider: SignInProvider) async {
        let previousState = state
        let hadSession = keychain.refreshToken != nil
        if !hadSession { state = .signingIn }
        do {
            let deviceID = keychain.deviceID
            let canEnrollDevice = signingKeys.enrollmentAvailabilityError() == nil
            let publicKey = canEnrollDevice ? try signingKeys.publicKeyBase64() : nil
            let code = switch provider {
            case .apple:
                try await appleSignInCode(purpose: "sign_in", deviceID: deviceID, publicKey: publicKey)
            case .google:
                try await googleSignInCode(deviceID: deviceID, publicKey: publicKey)
            }
            try await exchange(
                code,
                deviceID: deviceID,
                signingReason: canEnrollDevice ? "Confirm signing in to Conceptual Fitness" : nil
            )
            try await loadMe()
        } catch {
            if hadSession {
                state = previousState
            } else if Self.isCancellation(error) {
                state = .signedOut
            } else {
                state = .failed(Self.signInFailureMessage(for: error, provider: provider))
            }
        }
    }

    private func googleSignInCode(deviceID: String, publicKey: String?) async throws -> String {
        var query = ["device_id": deviceID]
        if let publicKey { query["device_public_key"] = publicKey }
        let callbackURL = try await googleCallback(path: "/auth/google/start-url", query: query, isAuthenticated: false)
        if let reason = Self.callbackReason(from: callbackURL) {
            throw SignInRefusal(reason: reason)
        }
        return try callbackValue("code", from: callbackURL)
    }

    private func googleSensitiveCallback(
        for purpose: SensitiveActionPurpose,
        deviceID: String,
        publicKey: String,
        isAuthenticated: Bool
    ) async throws -> URL {
        try await googleCallback(
            path: "/auth/google/sensitive-start-url",
            query: [
                "device_id": deviceID,
                "purpose": purpose.rawValue,
                "device_public_key": publicKey,
            ],
            isAuthenticated: isAuthenticated
        )
    }

    private func googleCallback(path: String, query: [String: String], isAuthenticated: Bool) async throws -> URL {
        let path = try Self.path(path, query: query)
        let start: StartURLResponse = isAuthenticated
            ? try await authenticatedRequest(path: path)
            : try await request(path: path)
        guard let authURL = URL(string: start.authorizationURL) else { throw AuthError.badURL }
        return try await authenticate(with: authURL)
    }

    private func exchange(_ code: String, deviceID: String, signingReason: String?) async throws {
        var body = ["code": code, "device_id": deviceID]
        if let signingReason {
            body["signature"] = try await signingKeys.signatureBase64(
                for: Self.transcript("auth-code-exchange", code, deviceID),
                reason: signingReason
            )
        }
        apply(try await post(path: "/auth/exchange", body: body))
    }

    private func appleSignInCode(purpose: String, deviceID: String, publicKey: String?) async throws -> String {
        let completion = try await completeAppleAuthorization(purpose: purpose, deviceID: deviceID, publicKey: publicKey)
        guard completion.status == "signed_in", let code = completion.code, !code.isEmpty else {
            throw AuthError.badCallback
        }
        return code
    }

    private func completeAppleAuthorization(
        purpose: String,
        deviceID: String,
        publicKey: String?
    ) async throws -> AppleCompletionResponse {
        var query = ["device_id": deviceID, "purpose": purpose]
        if let publicKey { query["device_public_key"] = publicKey }
        let path = try Self.path("/auth/apple/start", query: query)
        let start: AppleNonceResponse = purpose == "enroll_device"
            ? try await authenticatedRequest(path: path)
            : try await request(path: path)
        guard let services = await SignInServices.load().value else { throw AuthError.badCallback }
        let credential = try await services.appleCredential(
            hashedNonce: Self.sha256Hex(start.nonce),
            requestsProfile: purpose == "sign_in"
        )
        guard let identityToken = credential.identityToken.flatMap({ String(data: $0, encoding: .utf8) }),
              let authorizationCode = credential.authorizationCode.flatMap({ String(data: $0, encoding: .utf8) })
        else {
            throw AuthError.badCallback
        }
        var body = [
            "nonce": start.nonce,
            "identity_token": identityToken,
            "authorization_code": authorizationCode,
            "device_id": deviceID,
        ]
        if let givenName = credential.givenName { body["first_name"] = givenName }
        if let familyName = credential.familyName { body["last_name"] = familyName }
        let completion: AppleCompletionResponse = try await post(path: "/auth/apple/complete", body: body)
        keychain.appleUserID = credential.user
        return completion
    }

    private func appleCredentialWasRevoked() async -> Bool {
        guard let appleUserID = keychain.appleUserID else { return false }
        return await SignInServices.load().value?.isAppleCredentialRevoked(user: appleUserID) ?? false
    }

    private func appleCredentialWasRevokedBeforeLaunch() async -> Bool {
        let check = launchRevocationCheck ?? Task { await appleCredentialWasRevoked() }
        launchRevocationCheck = check
        return await check.value
    }

    func handleAppleCredentialRevoked() async {
        guard keychain.appleUserID != nil, keychain.refreshToken != nil else { return }
        await signOut()
    }

    func connectFitbit() async -> String? {
        do {
            let callbackURL = try await googleCallback(
                path: "/connections/google-health/start-url",
                query: ["device_id": keychain.deviceID],
                isAuthenticated: true
            )
            let outcome = Self.healthConnectionOutcome(from: callbackURL)
            try await loadMe()
            return outcome
        } catch {
            return Self.isCancellation(error) ? nil : "Fitbit wasn’t connected. Check your connection and try again."
        }
    }

    func signOut() async {
        if let refreshTask { _ = try? await refreshTask.value }
        let body = [
            "refresh_token": keychain.refreshToken ?? "",
            "device_id": keychain.deviceID,
        ]
        if var request = try? makeRequest(path: "/auth/logout", method: "POST", body: body) {
            if let accessToken { Self.authorize(&request, with: accessToken) }
            _ = try? await session.data(for: request)
        }
        clearCredentials()
        AppleHealthSync.shared.disable()
        state = .signedOut
    }

    private func clearCredentials() {
        credentialRevision += 1
        launchRevocationCheck = nil
        refreshTask?.cancel()
        refreshTask = nil
        accessToken = nil
        keychain.clearTokens()
        ResponseCache.shared.removeAll()
    }

    func authenticatedData(for url: URL) async throws -> Data {
        try await authenticatedData(for: URLRequest(url: url))
    }

    func authenticatedData(for request: URLRequest) async throws -> Data {
        let (data, response) = try await withAccessToken(request) { try await session.data(for: $0) }
        try Self.validate(response, data: data)
        return data
    }

    func authenticatedDownload(for request: URLRequest) async throws -> (URL, URLResponse) {
        let (url, response) = try await withAccessToken(request) { try await session.download(for: $0) }
        try Self.validate(response)
        return (url, response)
    }

    private func withAccessToken<Value>(
        _ request: URLRequest,
        perform: (URLRequest) async throws -> (Value, URLResponse)
    ) async throws -> (Value, URLResponse) {
        var request = request
        Self.authorize(&request, with: try await validAccessToken())
        let (value, response) = try await perform(request)
        guard (response as? HTTPURLResponse)?.statusCode == 401 else { return (value, response) }

        Self.authorize(&request, with: try await refreshAccessToken().accessToken)
        return try await perform(request)
    }

    private static func authorize(_ request: inout URLRequest, with accessToken: String) {
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
    }

    func authenticatedRequest<T: Decodable>(path: String) async throws -> T {
        try await authenticatedValue(for: makeRequest(path: path))
    }

    func authenticatedJSON<T: Decodable, Body: Encodable>(
        path: String,
        method: String,
        body: Body
    ) async throws -> T {
        try await authenticatedValue(for: makeRequest(path: path, method: method, body: body))
    }

    private func authenticatedValue<T: Decodable>(for request: URLRequest) async throws -> T {
        var request = request
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data = try await authenticatedData(for: request)
        return try JSONDecoder().decode(T.self, from: data)
    }

    @discardableResult
    func refreshSession() async throws -> AuthSession {
        try await loadMe()
    }

    func updateName(firstName: String, lastName: String?) async throws {
        let request = nextSessionRequest()
        var body = ["first_name": firstName]
        if let lastName { body["last_name"] = lastName }
        setAuthenticated(try await authenticatedJSON(path: "/auth/me", method: "PATCH", body: body), from: request)
    }

    func sensitiveActionGrant(for purpose: SensitiveActionPurpose) async throws -> String {
        guard purpose == .export || purpose == .deleteAccount else {
            throw AuthError.badCallback
        }
        do {
            return try await authorizeSensitiveAction(purpose)
        } catch let error as HTTPResponseError
            where error.statusCode == 409 && error.code == "device_key_enrollment_required" {
            try await enrollCurrentDevice()
            return try await authorizeSensitiveAction(purpose)
        } catch {
            if Self.isCancellation(error) { throw SensitiveActionError.cancelled }
            throw error
        }
    }

    func completeDeletionScheduling(userID: String, scheduledFor: Date) {
        if let provider = currentSignInProvider {
            UserDefaults.standard.set(provider.rawValue, forKey: Self.deletionProviderKey)
        }
        clearLocalData(userID: userID)
        clearCredentials()
        signingKeys.deleteKey()
        UserDefaults.standard.set(scheduledFor, forKey: Self.deletionDeadlineKey)
        state = .deletionScheduled(scheduledFor, nil)
    }

    func restoreDeletedAccount(using provider: SignInProvider) async {
        let savedDeadline = UserDefaults.standard.object(forKey: Self.deletionDeadlineKey) as? Date
        state = .signingIn
        do {
            if let error = signingKeys.enrollmentAvailabilityError() { throw error }
            let deviceID = keychain.deviceID
            let publicKey = try signingKeys.replaceKeyAndGetPublicKeyBase64()
            let grant = switch provider {
            case .apple:
                try Self.recoveryGrant(
                    from: try await completeAppleAuthorization(
                        purpose: SensitiveActionPurpose.recoverDeletion.rawValue,
                        deviceID: deviceID,
                        publicKey: publicKey
                    )
                )
            case .google:
                try recoveryGrant(from: try await googleSensitiveCallback(
                    for: .recoverDeletion, deviceID: deviceID, publicKey: publicKey, isAuthenticated: false
                ))
            }
            let signature = try await signingKeys.signatureBase64(
                for: Self.transcript("account-recovery", grant, deviceID),
                reason: "Confirm restoring your Conceptual Fitness account"
            )
            apply(try await post(
                path: "/account/deletion/recover",
                body: [
                    "sensitive_action_grant": grant,
                    "device_id": deviceID,
                    "signature": signature,
                ]
            ))
            clearScheduledDeletion()
            try await loadMe()
        } catch {
            let message = Self.isCancellation(error)
                ? nil
                : Self.message(for: error, fallback: "Account restoration is unavailable. Check you signed in the same way as before, or the recovery period may have ended.")
            if let savedDeadline {
                state = .deletionScheduled(savedDeadline, message)
            } else {
                state = .failed(message ?? "No recoverable account was found for that sign-in.")
            }
        }
    }

    nonisolated static func recoveryGrant(from completion: AppleCompletionResponse) throws -> String {
        guard completion.status == "authorized",
              completion.purpose == SensitiveActionPurpose.recoverDeletion.rawValue,
              let grant = completion.grant,
              !grant.isEmpty
        else {
            throw AuthError.badCallback
        }
        return grant
    }

    private func enrollCurrentDevice() async throws {
        if let error = signingKeys.enrollmentAvailabilityError() { throw error }
        let deviceID = keychain.deviceID
        let publicKey = try signingKeys.publicKeyBase64()
        let code = if currentSignInProvider == .apple {
            try await appleSignInCode(
                purpose: SensitiveActionPurpose.enrollDevice.rawValue,
                deviceID: deviceID,
                publicKey: publicKey
            )
        } else {
            try callbackValue("code", from: try await googleSensitiveCallback(
                for: .enrollDevice, deviceID: deviceID, publicKey: publicKey, isAuthenticated: true
            ))
        }
        try await exchange(
            code,
            deviceID: deviceID,
            signingReason: "Confirm linking this device to your Conceptual Fitness account"
        )
    }

    private var currentSignInProvider: SignInProvider? {
        if case .authenticated(let session) = state { return session.user.signInProvider }
        return keychain.appleUserID == nil ? nil : .apple
    }

    private func authorizeSensitiveAction(_ purpose: SensitiveActionPurpose) async throws -> String {
        let challenge: DeviceChallengeResponse = try await authenticatedJSON(
            path: "/auth/device/challenge",
            method: "POST",
            body: ["purpose": purpose.rawValue]
        )
        let signature = try await signingKeys.signatureBase64(
            for: Self.transcript("sensitive-action", purpose.rawValue, challenge.sessionID, challenge.challenge),
            reason: purpose == .export
                ? "Confirm exporting your Conceptual Fitness data"
                : "Confirm scheduling deletion of your Conceptual Fitness account"
        )
        let authorization: DeviceAuthorizationResponse = try await authenticatedJSON(
            path: "/auth/device/authorize",
            method: "POST",
            body: ["purpose": purpose.rawValue, "challenge": challenge.challenge, "signature": signature]
        )
        return authorization.sensitiveActionGrant
    }

    private func clearLocalData(userID: String) {
        localDataEpoch += 1
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys
            where key.hasPrefix("dailyInsight.v10.") || key.hasPrefix("history")
                || key.hasPrefix("journalReminder") || key.hasPrefix("journalPrompted")
                || key.hasPrefix(AppleHealthState.keyPrefix) {
            defaults.removeObject(forKey: key)
        }
        if let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            for folder in ["FitnessDrafts", "Journal"] {
                let file = applicationSupport
                    .appendingPathComponent(folder, isDirectory: true)
                    .appendingPathComponent("\(userID).json")
                try? FileManager.default.removeItem(at: file)
            }
        }
        if let temporaryItems = try? FileManager.default.contentsOfDirectory(
            at: FileManager.default.temporaryDirectory,
            includingPropertiesForKeys: nil
        ) {
            for item in temporaryItems
                where item.lastPathComponent.hasPrefix("conceptual-fitness-export-")
                    && item.pathExtension == "zip" {
                try? FileManager.default.removeItem(at: item)
            }
        }
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
    }

    func continueAfterRecoveryPeriod() {
        clearScheduledDeletion()
        state = .signedOut
    }

    private func clearScheduledDeletion() {
        UserDefaults.standard.removeObject(forKey: Self.deletionDeadlineKey)
        UserDefaults.standard.removeObject(forKey: Self.deletionProviderKey)
    }

    private func validAccessToken() async throws -> String {
        if let accessToken {
            return accessToken
        }
        if await appleCredentialWasRevokedBeforeLaunch() { throw CancellationError() }
        return try await refreshAccessToken().accessToken
    }

    private func refreshAccessToken() async throws -> TokenResponse {
        if let refreshTask {
            return try await refreshTask.value
        }
        guard let refreshToken = keychain.refreshToken else {
            throw AuthError.missingRefreshToken
        }
        let deviceID = keychain.deviceID
        let revision = credentialRevision
        let task = Task<TokenResponse, Error> {
            defer { if revision == credentialRevision { refreshTask = nil } }
            let response: TokenResponse = try await post(
                path: "/auth/refresh",
                body: ["refresh_token": refreshToken, "device_id": deviceID]
            )
            guard revision == credentialRevision else { throw CancellationError() }
            apply(response)
            return response
        }
        refreshTask = task
        return try await task.value
    }

    private func apply(_ response: TokenResponse) {
        accessToken = response.accessToken
        keychain.refreshToken = response.refreshToken
    }

    @discardableResult
    private func loadMe() async throws -> AuthSession {
        let revision = credentialRevision
        let request = nextSessionRequest()
        let session: AuthSession = try await authenticatedRequest(path: "/auth/me")
        guard revision == credentialRevision else { throw CancellationError() }
        setAuthenticated(session, from: request)
        return session
    }

    private func nextSessionRequest() -> Int {
        sessionRequests += 1
        return sessionRequests
    }

    private func setAuthenticated(_ session: AuthSession, from request: Int) {
        guard request > latestSessionRequest else { return }
        latestSessionRequest = request
        if keychain.cachedSession(baseURL: baseURL) != session {
            keychain.cacheSession(session, baseURL: baseURL)
        }
        publishAuthenticated(session)
    }

    private func publishAuthenticated(_ session: AuthSession) {
        guard state != .authenticated(session) else { return }
        state = .authenticated(session)
    }

    private func request<T: Decodable>(path: String) async throws -> T {
        try await send(makeRequest(path: path))
    }

    private func post<T: Decodable>(path: String, body: [String: String]) async throws -> T {
        try await send(makeRequest(path: path, method: "POST", body: body))
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, response) = try await session.data(for: request)
        try Self.validate(response, data: data)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func makeRequest(path: String) throws -> URLRequest {
        guard let url = URL(string: path, relativeTo: baseURL)?.absoluteURL else {
            throw AuthError.badURL
        }
        return URLRequest(url: url)
    }

    private func makeRequest(path: String, method: String, body: some Encodable) throws -> URLRequest {
        var request = try makeRequest(path: path)
        request.httpMethod = method
        request.httpBody = try JSONEncoder().encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    private func authenticate(with url: URL) async throws -> URL {
        guard let services = await SignInServices.load().value else { throw AuthError.badCallback }
        return try await services.webCallback(from: url, scheme: callbackScheme)
    }

    private func callbackValue(_ name: String, from callbackURL: URL) throws -> String {
        guard callbackURL.scheme == callbackScheme,
              callbackURL.host == "auth",
              callbackURL.path == "/callback",
              let value = Self.queryValue(name, in: callbackURL),
              !value.isEmpty
        else {
            throw AuthError.badCallback
        }
        return value
    }

    private func recoveryGrant(from callbackURL: URL) throws -> String {
        let grant = try callbackValue("grant", from: callbackURL)
        guard Self.queryValue("status", in: callbackURL) == "authorized",
              Self.queryValue("purpose", in: callbackURL) == SensitiveActionPurpose.recoverDeletion.rawValue
        else {
            throw AuthError.badCallback
        }
        return grant
    }

    private nonisolated static func queryValue(_ name: String, in url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    nonisolated static func healthConnectionOutcome(from callbackURL: URL) -> String? {
        let status = queryValue("status", in: callbackURL)
        if status == "health_connected" || status == "health_connected_queued" { return nil }
        switch callbackReason(from: callbackURL) {
        case "health_account_in_use":
            return "That Fitbit account is already connected to a different Conceptual Fitness account."
        case "google_account_in_use":
            return "That Google account signs in to a different Conceptual Fitness account."
        default:
            return "Fitbit wasn’t connected. You can try again."
        }
    }

    nonisolated static func callbackReason(from callbackURL: URL) -> String? {
        guard queryValue("status", in: callbackURL) == "error" else { return nil }
        return queryValue("reason", in: callbackURL) ?? "oauth_failed"
    }

    nonisolated static func signInFailureMessage(for error: Error, provider: SignInProvider) -> String {
        let reason = (error as? SignInRefusal)?.reason ?? (error as? HTTPResponseError)?.code
        switch reason {
        case "google_account_in_use":
            return "This Google account provides Fitbit data for another account, so it can’t be used to sign in."
        case "account_pending_deletion":
            return "This account is scheduled for deletion. Restore it to sign in again."
        default:
            if let message = (error as? SensitiveActionError)?.errorDescription { return message }
            if SignInServicesFailure(error) == .appleUnavailable {
                return "Sign in with Apple isn’t available. Check you’re signed in to an Apple Account in Settings."
            }
            return provider == .apple
                ? "Sign in with Apple didn’t finish. Check your connection and try again."
                : "Sign in failed. Check your connection and try again."
        }
    }

    nonisolated static func sha256Hex(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func validate(_ response: URLResponse, data: Data? = nil) throws {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = data.flatMap { body -> String? in
                guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let detail = json["detail"] as? [String: Any]
                else { return nil }
                return detail["code"] as? String
            }
            throw HTTPResponseError(
                statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0,
                code: code
            )
        }
    }

    private static func path(_ path: String, query: [String: String]) throws -> String {
        var components = URLComponents()
        components.path = path
        components.queryItems = query.sorted { $0.key < $1.key }.map(URLQueryItem.init)
        guard let result = components.string else { throw AuthError.badURL }
        return result
    }

    private static func transcript(_ fields: String...) -> Data {
        let allFields = ["conceptual-fitness/device-proof/v1"] + fields
        return allFields.reduce(into: Data()) { result, field in
            let data = Data(field.utf8)
            var length = UInt32(data.count).bigEndian
            withUnsafeBytes(of: &length) { result.append(contentsOf: $0) }
            result.append(data)
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if case SensitiveActionError.cancelled = error { return true }
        if SignInServicesFailure(error) == .cancelled { return true }
        let error = error as NSError
        return error.domain == LAError.errorDomain && [
            LAError.userCancel.rawValue,
            LAError.appCancel.rawValue,
            LAError.systemCancel.rawValue,
        ].contains(error.code)
    }

    static func sensitiveActionMessage(for error: Error, fallback: String) -> String? {
        if isCancellation(error) { return nil }
        return message(for: error, fallback: fallback)
    }

    private static func message(for error: Error, fallback: String) -> String {
        (error as? SensitiveActionError)?.errorDescription ?? fallback
    }

    #if DEBUG
    static func deletionPreview(deadline: Date) -> AuthStore {
        let store = AuthStore()
        store.state = .deletionScheduled(deadline, nil)
        return store
    }
    #endif
}

private struct DeviceChallengeResponse: Decodable {
    let challenge: String
    let sessionID: String

    enum CodingKeys: String, CodingKey {
        case challenge
        case sessionID = "session_id"
    }
}

private struct DeviceAuthorizationResponse: Decodable {
    let sensitiveActionGrant: String

    enum CodingKeys: String, CodingKey {
        case sensitiveActionGrant = "sensitive_action_grant"
    }
}
