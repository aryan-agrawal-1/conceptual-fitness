import SwiftUI
import FoundationModels
import BackgroundTasks
import UserNotifications

@main
struct ConceptualFitnessApp: App {
    @StateObject private var authStore: AuthStore

    init() {
        UNUserNotificationCenter.current().delegate = JournalNotificationRouter.shared
        let store = AuthStore()
        _authStore = StateObject(wrappedValue: store)
        AppleHealthSync.shared.resumeIfEnabled(authStore: store)
        #if DEBUG
        if LaunchArguments.contains("-BakeDeviceModels") {
            Task { await DeviceReplicas.load().value?.bake() }
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            rootView
        }
        .backgroundTask(.appRefresh("com.conceptualfitness.history")) {
            let coordinator = await AppSyncCoordinator(
                client: DashboardAPIClient(authStore: authStore),
                connection: authStore.connectedSession?.healthConnection
            )
            await coordinator.checkHistory()
            await coordinator.scheduleHistoryCheck()
        }
    }

    @ViewBuilder
    private var rootView: some View {
        #if DEBUG
        if let deviceStill = DeviceStillPreview.current {
            deviceStill
        } else if let accountDeletionPreview = AccountDeletionPreviewState.current {
            accountDeletionPreview.view
        } else if let accountExportPreview = AccountExportPreviewState.current {
            accountExportPreview.view
        } else if let historyPreview = HistoryPreviewState.current {
            historyPreview.view
        } else if LaunchArguments.contains("-WeatherLab") {
            WeatherBackgroundDebugControlsView()
        } else if LaunchArguments.contains("-FoundationModelsSmokeTest") {
            FoundationModelsSmokeTestView()
        } else if LaunchArguments.contains("-VO2MaxDetailPreview") {
            NavigationStack {
                VO2MaxDetailView(client: DashboardAPIClient(), previewDetail: VO2PreviewData.detail(for: .year))
            }
        } else if let previewState = DashboardPreviewLaunchState.current {
            previewState.view
        } else {
            AuthGateView(authStore: authStore)
        }
        #else
        AuthGateView(authStore: authStore)
        #endif
    }
}

#if DEBUG
private struct FoundationModelsSmokeTestView: View {
    @State private var status = "Starting FoundationModels smoke test..."

    var body: some View {
        VStack(spacing: 12) {
            Text("FoundationModels Smoke Test")
                .font(.headline)
            Text(status)
                .font(.body.monospaced())
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
        }
        .task { await run() }
    }

    @MainActor
    private func run() async {
        guard #available(iOS 26.0, *) else {
            return report("unavailable: iOS < 26")
        }

        let model = SystemLanguageModel.default
        guard model.availability == .available else {
            return report("availability=\(String(describing: model.availability))")
        }

        do {
            let session = LanguageModelSession(model: model, instructions: "Reply with one word.")
            let response = try await session.respond(
                to: "Reply with only the word OK.",
                options: GenerationOptions(temperature: 0.0, maximumResponseTokens: 8)
            )
            report("success: \(response.content)")
        } catch {
            report("failed: \(String(describing: error))")
        }
    }

    private func report(_ outcome: String) {
        status = outcome
        print("[FoundationModelsSmokeTest] \(outcome)")
    }
}

@MainActor
private enum DashboardPreviewLaunchState: String {
    case ai
    case noAI
    case noAINoLocation
    case failed

    static var current: DashboardPreviewLaunchState? {
        LaunchArguments.value(after: "-DashboardPreviewState").flatMap(Self.init)
    }

    var view: some View {
        NavigationStack {
            DashboardView(
                client: DashboardAPIClient(),
                syncCoordinator: AppSyncCoordinator(client: DashboardAPIClient()),
                weatherProvider: WeatherProvider(),
                locationProvider: LocationProvider(),
                insightProvider: DailyInsightProvider(),
                firstName: "Aryan",
                weatherEnabled: weatherEnabled,
                previewLoadState: loadState,
                greetingOverride: "Good evening, Aryan"
            )
        }
    }

    private var loadState: DashboardLoadState {
        self == .failed
            ? .failed("Your latest health data couldn’t be loaded. Check your connection and try again.")
            : .loaded(self == .ai ? .sample : .previewWithoutInsights())
    }

    private var weatherEnabled: Bool {
        self != .noAINoLocation && self != .failed
    }
}
#endif
