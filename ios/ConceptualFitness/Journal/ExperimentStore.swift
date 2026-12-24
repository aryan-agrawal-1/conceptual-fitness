import Foundation
import OSLog
import SwiftUI

@MainActor
final class ExperimentStore: ObservableObject {
    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case failed
    }

    enum Action: Equatable {
        case idle
        case working
        case failed(String)
    }

    @Published private(set) var experiment: Experiment?
    @Published private(set) var phase = Phase.idle
    @Published private(set) var action = Action.idle
    private let connection: InsightsConnection
    private var isLoading = false
    private var revision = 0
    private static let path = "/insights/experiment"
    private let logger = Logger(subsystem: "ConceptualFitness", category: "Experiments")

    init(authStore: AuthStore, cache: ResponseCache? = nil, currentUserID: (@MainActor () -> String?)? = nil,
         perform: (@MainActor (URLRequest) async throws -> Data)? = nil) {
        connection = InsightsConnection(authStore: authStore, cache: cache, currentUserID: currentUserID, perform: perform)
    }

    var active: Experiment? { experiment?.isActive == true ? experiment : nil }

    func isRunning(_ story: PatternStory) -> Bool {
        guard let active else { return false }
        return active.inputId == story.inputId && active.stratum == story.stratum
    }

    func load() async {
        guard connection.isCurrent, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        showLastResponse()
        if phase != .loaded { phase = .loading }
        let startedRevision = revision
        do {
            let next = try await send(URLRequest(url: connection.url("insights/experiment")))
            guard connection.isCurrent, startedRevision == revision else { return }
            show(next)
            logger.info("Experiment loaded; present=\(next.experiment != nil)")
        } catch where InsightsConnection.isCancellation(error) {
            enter(experiment == nil ? .idle : .loaded)
        } catch {
            enter(experiment == nil ? .failed : .loaded)
            logger.error("Experiment load failed; status=\(InsightsConnection.status(error)); reason=request_failure")
        }
    }

    func setup(for finding: PatternFinding) async throws -> ExperimentSetup {
        guard var components = URLComponents(url: connection.url("insights/experiment/setup"), resolvingAgainstBaseURL: false)
        else { throw URLError(.badURL) }
        components.queryItems = [URLQueryItem(name: "pair_id", value: finding.pairId),
                                 URLQueryItem(name: "stratum", value: finding.stratum)]
        guard let address = components.url else { throw URLError(.badURL) }
        let data = try await connection.perform(URLRequest(url: address))
        return try await JournalCoding.decodeInBackground(ExperimentSetupResponse.self, from: data).setup
    }

    @discardableResult
    func start(_ finding: PatternFinding, change: String? = nil) async -> Bool {
        let body = ExperimentStartRequest(pairId: finding.pairId, stratum: finding.stratum, behaviourId: change)
        guard let request = try? connection.post("insights/experiment", body: body) else { return false }
        return await run(request, name: "start")
    }

    @discardableResult
    func restart() async -> Bool {
        await run(connection.post("insights/experiment/restart"), name: "restart")
    }

    @discardableResult
    func stop() async -> Bool {
        await run(connection.post("insights/experiment/stop"), name: "stop")
    }

    func clearError() {
        if case .failed = action { action = .idle }
    }

    private func run(_ request: URLRequest, name: String) async -> Bool {
        guard connection.isCurrent, action != .working else { return false }
        action = .working
        do {
            let next = try await send(request)
            guard connection.isCurrent else { return false }
            revision += 1
            show(next)
            action = .idle
            logger.info("Experiment \(name, privacy: .public) succeeded")
            return true
        } catch {
            let code = (error as? HTTPResponseError)?.code
            action = .failed(Self.message(code, name: name))
            logger.error("Experiment \(name, privacy: .public) failed; status=\(InsightsConnection.status(error)); code=\(code ?? "none", privacy: .public)")
            if ["experiment_active", "no_active_experiment", "nothing_to_restart"].contains(code) { await reload() }
            return false
        }
    }

    private func reload() async {
        phase = .idle
        isLoading = false
        revision += 1
        await load()
    }

    private func send(_ request: URLRequest) async throws -> ExperimentResponse {
        let userID = connection.currentUserID()
        let startedRevision = revision
        let data = try await connection.perform(request)
        let response = try await JournalCoding.decodeInBackground(ExperimentResponse.self, from: data)
        if startedRevision == revision {
            connection.remember(data, decoded: response, for: Self.path, userID: userID)
        }
        return response
    }

    private func showLastResponse() {
        guard phase == .idle, experiment == nil,
              let last: ExperimentResponse = connection.lastResponse(for: Self.path) else { return }
        show(last)
    }

    private func show(_ response: ExperimentResponse) {
        if experiment != response.experiment { experiment = response.experiment }
        enter(.loaded)
    }

    private func enter(_ next: Phase) {
        if phase != next { phase = next }
    }

    static func message(_ code: String?, name: String) -> String {
        switch code {
        case "experiment_active": "Another experiment is already running. Stop it first to start a new one."
        case "not_testable": "This pattern can’t be tested right now. It may have changed since you opened it."
        case "no_active_experiment": "This experiment has already ended."
        case "change_not_available": "That change isn’t available any more. Go back and pick another one."
        case "nothing_to_restart": "This experiment can’t be restarted any more."
        default: "Couldn’t \(name) the experiment. Check your connection and try again."
        }
    }
}
