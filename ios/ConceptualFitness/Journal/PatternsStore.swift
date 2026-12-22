import Foundation
import OSLog
import SwiftUI

@MainActor
final class PatternsStore: ObservableObject {
    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case failed
    }

    @Published private(set) var response: PatternsResponse? {
        didSet {
            boards = [:]
            knownPreferredGroup = nil
        }
    }
    @Published private(set) var isShowingLastResponse = false
    @Published private(set) var phase = Phase.idle
    @Published private(set) var refreshFailed = false
    private let authStore: AuthStore
    private let dataEpoch: Int
    private let perform: @MainActor (URLRequest) async throws -> Data
    private let cache: ResponseCache
    private let currentUserID: @MainActor () -> String?
    private var isLoading = false
    private var boards: [PatternGroup: PatternBoard] = [:]
    private var knownPreferredGroup: PatternGroup?
    private static let path = "/insights/patterns"
    private let logger = Logger(subsystem: "ConceptualFitness", category: "Patterns")
    @Published private var reported = Set<PatternSeenKey>()

    init(authStore: AuthStore, cache: ResponseCache? = nil, currentUserID: (@MainActor () -> String?)? = nil,
         perform: (@MainActor (URLRequest) async throws -> Data)? = nil) {
        self.authStore = authStore
        self.cache = cache ?? .shared
        self.currentUserID = currentUserID ?? { authStore.connectedSession?.user.id }
        self.perform = perform ?? { try await authStore.authenticatedData(for: $0) }
        dataEpoch = authStore.localDataEpoch
    }

    var newFindings: Int {
        (response?.stories ?? []).filter { story in
            story.findings.contains { $0.unseen && !reported.contains(PatternSeenKey(pairId: $0.pairId, stratum: $0.stratum)) }
        }.count
    }

    func isUnreported(_ finding: PatternFinding) -> Bool {
        !reported.contains(PatternSeenKey(pairId: finding.pairId, stratum: finding.stratum))
    }

    var preferredGroup: PatternGroup {
        if let knownPreferredGroup { return knownPreferredGroup }
        let group = PatternBoard.preferredGroup(response?.stories ?? [])
        knownPreferredGroup = group
        return group
    }

    func board(for group: PatternGroup) -> PatternBoard {
        if let board = boards[group] { return board }
        let board = PatternBoard(response?.stories ?? [], group: group)
        boards[group] = board
        return board
    }

    func showLastResponse() {
        guard response == nil, authStore.localDataEpoch == dataEpoch, let userID = currentUserID(),
              let last: PatternsResponse = cache.value(for: Self.path, userID: userID, decoder: JournalCoding.decoder())
        else { return }
        isShowingLastResponse = true
        response = last.withNothingNew
        phase = .loaded
    }

    func load() async {
        guard authStore.localDataEpoch == dataEpoch, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        showLastResponse()
        if response == nil { phase = .loading }
        let userID = currentUserID()
        do {
            let request = URLRequest(url: authStore.baseURL.appendingPathComponent("insights/patterns"))
            let data = try await perform(request)
            let next = try await JournalCoding.decodeInBackground(PatternsResponse.self, from: data)
            guard authStore.localDataEpoch == dataEpoch else { return }
            if let userID, currentUserID() == userID {
                cache.store(data, decoded: next, for: Self.path, userID: userID)
            }
            if response != next { response = next }
            if isShowingLastResponse { isShowingLastResponse = false }
            if refreshFailed { refreshFailed = false }
            if phase != .loaded { phase = .loaded }
            logger.info("Patterns loaded; status=\(next.status, privacy: .public); stories=\(next.stories.count)")
        } catch where error is CancellationError || (error as? URLError)?.code == .cancelled {
            if response == nil { phase = .idle }
        } catch {
            let status = (error as? HTTPResponseError)?.statusCode ?? 0
            if !refreshFailed { refreshFailed = true }
            if response == nil { phase = .failed }
            logger.error("Patterns load failed; status=\(status); reason=request_failure")
        }
    }

    func markSeen(_ story: PatternStory) async {
        await markSeen(story.findings)
    }

    func markSeen(_ findings: [PatternFinding]) async {
        let keys = findings.filter { $0.unseen && $0.state.isFinding }
            .map { PatternSeenKey(pairId: $0.pairId, stratum: $0.stratum) }
            .filter { !reported.contains($0) }
        guard !keys.isEmpty, authStore.localDataEpoch == dataEpoch else { return }
        reported.formUnion(keys)
        do {
            var request = URLRequest(url: authStore.baseURL.appendingPathComponent("insights/patterns/seen"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JournalCoding.encoder().encode(PatternSeenRequest(patterns: keys))
            _ = try await perform(request)
            logger.info("Patterns marked seen; count=\(keys.count)")
        } catch {
            reported.subtract(keys)
            let status = (error as? HTTPResponseError)?.statusCode ?? 0
            logger.error("Patterns seen failed; status=\(status); reason=request_failure")
        }
    }
}
