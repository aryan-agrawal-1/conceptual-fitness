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
    private let connection: InsightsConnection
    private var isLoading = false
    private var boards: [PatternGroup: PatternBoard] = [:]
    private var knownPreferredGroup: PatternGroup?
    private static let path = "/insights/patterns"
    private let logger = Logger(subsystem: "ConceptualFitness", category: "Patterns")
    @Published private var reported = Set<PatternSeenKey>()

    init(authStore: AuthStore, cache: ResponseCache? = nil, currentUserID: (@MainActor () -> String?)? = nil,
         perform: (@MainActor (URLRequest) async throws -> Data)? = nil) {
        connection = InsightsConnection(authStore: authStore, cache: cache, currentUserID: currentUserID, perform: perform)
    }

    var newFindings: Int {
        (response?.stories ?? []).filter { story in
            story.findings.contains { $0.unseen && isUnreported($0) }
        }.count
    }

    func isUnreported(_ finding: PatternFinding) -> Bool {
        !reported.contains(PatternSeenKey(finding))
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
        guard response == nil, connection.isCurrent,
              let last: PatternsResponse = connection.lastResponse(for: Self.path) else { return }
        isShowingLastResponse = true
        response = last.withNothingNew
        phase = .loaded
    }

    func load() async {
        guard connection.isCurrent, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        showLastResponse()
        if response == nil { phase = .loading }
        let userID = connection.currentUserID()
        do {
            let data = try await connection.perform(URLRequest(url: connection.url("insights/patterns")))
            let next = try await JournalCoding.decodeInBackground(PatternsResponse.self, from: data)
            guard connection.isCurrent else { return }
            connection.remember(data, decoded: next, for: Self.path, userID: userID)
            if response != next { response = next }
            if isShowingLastResponse { isShowingLastResponse = false }
            if refreshFailed { refreshFailed = false }
            if phase != .loaded { phase = .loaded }
            logger.info("Patterns loaded; status=\(next.status, privacy: .public); stories=\(next.stories.count)")
        } catch where InsightsConnection.isCancellation(error) {
            if response == nil { phase = .idle }
        } catch {
            if !refreshFailed { refreshFailed = true }
            if response == nil { phase = .failed }
            logger.error("Patterns load failed; status=\(InsightsConnection.status(error)); reason=request_failure")
        }
    }

    var isBeingUpdated: Bool {
        guard let run = response?.run else { return false }
        return !run.current && !run.lastAttemptFailed && !refreshFailed
    }

    /// Journal changes are checked shortly after the last one, so this loads the new results once they are ready.
    func followUpdate(every interval: Duration = .seconds(5), attempts: Int = 12) async {
        for _ in 0..<attempts where isBeingUpdated {
            do { try await Task.sleep(for: interval) } catch { return }
            await load()
        }
    }

    func markSeen(_ findings: [PatternFinding]) async {
        let keys = findings.filter { $0.unseen && $0.state.isFinding && isUnreported($0) }.map(PatternSeenKey.init)
        guard !keys.isEmpty, connection.isCurrent else { return }
        reported.formUnion(keys)
        do {
            _ = try await connection.perform(
                connection.post("insights/patterns/seen", body: PatternSeenRequest(patterns: keys)))
            logger.info("Patterns marked seen; count=\(keys.count)")
        } catch {
            reported.subtract(keys)
            logger.error("Patterns seen failed; status=\(InsightsConnection.status(error)); reason=request_failure")
        }
    }
}
