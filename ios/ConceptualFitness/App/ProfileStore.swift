import OSLog
import SwiftUI

private struct ProfileUnitsKey: EnvironmentKey {
    static let defaultValue = ProfileUnits.metric
}

extension EnvironmentValues {
    var profileUnits: ProfileUnits {
        get { self[ProfileUnitsKey.self] }
        set { self[ProfileUnitsKey.self] = newValue }
    }
}

@MainActor
final class ProfileStore: ObservableObject {
    @Published private(set) var profile: AccountProfile?
    @Published private(set) var isLoading = false
    @Published private(set) var loadError: String?
    @Published private(set) var revision = 0
    let authStore: AuthStore
    private static let path = "/profile"
    private let logger = Logger(subsystem: "ConceptualFitness", category: "Profile")
    private let userID: String
    private(set) var hasLoaded = false

    init(authStore: AuthStore, userID: String) {
        self.authStore = authStore
        self.userID = userID
        profile = ResponseCache.shared.value(for: Self.path, userID: userID)
    }

    func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        let startedRevision = revision
        do {
            let (response, data) = try await fetch(URLRequest(url: authStore.baseURL.appending(path: Self.path)))
            guard !Task.isCancelled, startedRevision == revision else { return }
            remember(response, data)
            hasLoaded = true
            if profile != response { profile = response }
            if loadError != nil { loadError = nil }
        } catch {
            guard !Task.isCancelled, startedRevision == revision else { return }
            loadError = "Your profile couldn’t load. Check your connection and try again."
            logFailure("load", error: error)
        }
    }

    func update(_ fields: [String: ProfileValue]) async throws {
        var request = URLRequest(url: authStore.baseURL.appending(path: Self.path))
        request.httpMethod = "PATCH"
        request.httpBody = try JSONEncoder().encode(fields)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (response, data) = try await fetch(request)
        remember(response, data)
        hasLoaded = true
        revision += 1
        profile = response
        loadError = nil
    }

    private func fetch(_ request: URLRequest) async throws -> (AccountProfile, Data) {
        var request = request
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data = try await authStore.authenticatedData(for: request)
        return (try JSONDecoder().decode(AccountProfile.self, from: data), data)
    }

    private func remember(_ profile: AccountProfile, _ data: Data) {
        guard authStore.connectedSession?.user.id == userID else { return }
        ResponseCache.shared.store(data, decoded: profile, for: Self.path, userID: userID)
    }

    func logFailure(_ operation: String, error: Error) {
        let status = (error as? HTTPResponseError)?.statusCode ?? 0
        logger.error("Profile \(operation, privacy: .public) failed; type=\(String(describing: type(of: error)), privacy: .public); status=\(status)")
    }
}
