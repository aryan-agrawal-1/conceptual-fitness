import SwiftUI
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
            Task { await DeviceReplicas.loading.value?.bake() }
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
        } else if LaunchArguments.contains("-WeatherLab") {
            WeatherBackgroundDebugControlsView()
        } else {
            AuthGateView(authStore: authStore)
        }
        #else
        AuthGateView(authStore: authStore)
        #endif
    }
}
