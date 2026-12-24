import Foundation

@MainActor
struct InsightsConnection {
    let perform: @MainActor (URLRequest) async throws -> Data
    let currentUserID: @MainActor () -> String?
    private let authStore: AuthStore
    private let cache: ResponseCache
    private let dataEpoch: Int

    init(authStore: AuthStore, cache: ResponseCache?, currentUserID: (@MainActor () -> String?)?,
         perform: (@MainActor (URLRequest) async throws -> Data)?) {
        self.authStore = authStore
        self.cache = cache ?? .shared
        self.currentUserID = currentUserID ?? { authStore.connectedSession?.user.id }
        self.perform = perform ?? { try await authStore.authenticatedData(for: $0) }
        dataEpoch = authStore.localDataEpoch
    }

    var isCurrent: Bool { authStore.localDataEpoch == dataEpoch }

    func url(_ path: String) -> URL { authStore.baseURL.appendingPathComponent(path) }

    func post(_ path: String) -> URLRequest {
        var request = URLRequest(url: url(path))
        request.httpMethod = "POST"
        return request
    }

    func post(_ path: String, body: some Encodable) throws -> URLRequest {
        var request = post(path)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JournalCoding.encoder().encode(body)
        return request
    }

    func lastResponse<Response: Decodable>(for path: String) -> Response? {
        guard let userID = currentUserID() else { return nil }
        return cache.value(for: path, userID: userID, decoder: JournalCoding.decoder())
    }

    func remember<Response: Decodable>(_ data: Data, decoded: Response, for path: String, userID: String?) {
        guard let userID, isCurrent, currentUserID() == userID else { return }
        cache.store(data, decoded: decoded, for: path, userID: userID)
    }

    static func status(_ error: Error) -> Int { (error as? HTTPResponseError)?.statusCode ?? 0 }

    static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }
}
