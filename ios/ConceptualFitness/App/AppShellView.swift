import SwiftUI

struct AppShellView: View {
    @ObservedObject var authStore: AuthStore
    let session: AuthSession
    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedTab: AppTab = .dashboard
    @State private var dashboardPath: [AppRoute] = []
    @State private var fitnessPath: [AppRoute] = []
    @State private var nutritionPath: [AppRoute] = []
    @State private var insightsPath: [AppRoute] = []
    @State private var insightsSegment = InsightsSegment.journal
    @StateObject private var syncCoordinator: AppSyncCoordinator
    @StateObject private var profileStore: ProfileStore
    @StateObject private var journalStore: JournalStore
    @StateObject private var journalReminders: JournalReminders
    @StateObject private var patternsStore: PatternsStore
    @StateObject private var experimentStore: ExperimentStore
    @StateObject private var fitnessStore: SharedFitnessStore
    @StateObject private var nutritionStore: NutritionStore
    @ObservedObject private var notificationRouter = JournalNotificationRouter.shared
    @State private var checkIn: JournalCheckInSelection?

    @StateObject private var locationProvider = LocationProvider()

    private let weatherProvider = WeatherProvider()
    private let insightProvider = DailyInsightProvider()

    init(authStore: AuthStore, session: AuthSession) {
        self.authStore = authStore
        self.session = session
        _profileStore = StateObject(wrappedValue: ProfileStore(authStore: authStore, userID: session.user.id))
        _journalStore = StateObject(wrappedValue: JournalStore(authStore: authStore, userID: session.user.id))
        _journalReminders = StateObject(wrappedValue: JournalReminders(userID: session.user.id))
        _patternsStore = StateObject(wrappedValue: PatternsStore(authStore: authStore))
        _experimentStore = StateObject(wrappedValue: ExperimentStore(authStore: authStore))
        _fitnessStore = StateObject(wrappedValue: SharedFitnessStore(authStore: authStore, userID: session.user.id))
        _nutritionStore = StateObject(wrappedValue: NutritionStore(authStore: authStore, userID: session.user.id))
        #if DEBUG
        _selectedTab = State(
            initialValue: LaunchArguments.contains("-OpenInsightsTab")
                ? .insights
                : LaunchArguments.contains("-OpenFitnessTab")
                ? .fitness
                : LaunchArguments.contains("-OpenNutritionTab")
                ? .nutrition
                : .dashboard
        )
        _insightsSegment = State(initialValue: LaunchArguments.contains("-OpenPatterns") ? .patterns : .journal)
        #endif
        _syncCoordinator = StateObject(
            wrappedValue: AppSyncCoordinator(
                client: DashboardAPIClient(authStore: authStore),
                connection: session.healthConnection
            )
        )
    }

    var body: some View {
        let appClient = DashboardAPIClient(authStore: authStore, userID: session.user.id)

        TabView(selection: $selectedTab) {
            tab(.dashboard, path: $dashboardPath, client: appClient) {
                DashboardView(
                    client: appClient,
                    syncCoordinator: syncCoordinator,
                    weatherProvider: weatherProvider,
                    locationProvider: locationProvider,
                    insightProvider: insightProvider,
                    firstName: session.user.firstName,
                    weatherEnabled: profileStore.profile?.weatherEnabled ?? session.profile.weatherEnabled,
                    profileStore: profileStore,
                    journalReminders: journalReminders,
                    nutritionStore: nutritionStore,
                    openNutrition: { selectedTab = .nutrition }
                )
            }
            tab(.fitness, path: $fitnessPath, client: appClient) {
                FitnessView(authStore: authStore, userID: session.user.id)
            }
            tab(.nutrition, path: $nutritionPath, client: appClient) {
                NutritionView(store: nutritionStore, sex: profileStore.profile?.sex) {
                    await syncCoordinator.syncIfNeeded()
                    await nutritionStore.synchronize()
                }
            }
            tab(.insights, path: $insightsPath, client: appClient) {
                InsightsView(journal: journalStore, reminders: journalReminders, patterns: patternsStore,
                             onboardedAt: onboardedAt, segment: $insightsSegment)
            }
        }
        .tint(HealthTheme.color(for: .activity))
        .environment(\.profileUnits, profileStore.profile?.unitSystem ?? .metric)
        .sheet(item: $checkIn) {
            JournalCheckInView(store: journalStore, reminders: journalReminders, day: $0.day)
        }
        .environmentObject(experimentStore)
        .environmentObject(fitnessStore)
        .task { await experimentStore.load() }
        .task { await profileStore.load() }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                if UIApplication.shared.applicationState == .active, journalStore.needsRetry {
                    await journalStore.synchronize()
                }
                if UIApplication.shared.applicationState == .active, nutritionStore.needsRetry {
                    await nutritionStore.synchronize()
                }
            }
        }
        .onDisappear {
            journalStore.stop()
            journalReminders.stop()
            nutritionStore.stop()
        }
        .onChange(of: profileStore.profile?.timezone ?? journalStore.timezone, initial: true) { _, timezone in
            if let timezone { nutritionStore.timezone = timezone }
        }
        .onChange(of: syncCoordinator.refreshToken) { _, _ in Task { await nutritionStore.synchronize() } }
        .onChange(of: reminderInputs) { _, _ in journalReminders.refresh(journalStore.snapshot) }
        .onChange(of: notificationRouter.openRequested) { _, _ in presentCheckInIfNeeded() }
        .onChange(of: selectedTab) { _, _ in presentCheckInIfNeeded() }
        .onChange(of: profileStore.revision) { _, _ in syncCoordinator.scoresDidChange() }
        .onChange(of: journalStore.scoresRevision) { _, _ in syncCoordinator.scoresDidChange() }
        .onChange(of: session.healthConnection) { _, connection in syncCoordinator.updateConnection(connection) }
        .onReceive(nutritionStore.$snapshot) { saveToAppleHealth($0) }
        .task { await syncCoordinator.monitorHistory() }
        #if DEBUG
        .task { await ScreenTour.run { await show($0, client: appClient) } }
        #endif
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .background { syncCoordinator.scheduleHistoryCheck() }
            guard phase == .active else { return }
            Task {
                await journalStore.synchronize()
                journalReminders.refresh(journalStore.snapshot)
                presentCheckInIfNeeded()
            }
            Task { await syncCoordinator.refresh() }
            Task { await nutritionStore.synchronize() }
            saveToAppleHealth(nutritionStore.snapshot)
        }
    }

    private func saveToAppleHealth(_ snapshot: NutritionSnapshot) {
        guard session.healthConnection.connectedDevice == .appleWatch else { return }
        Task { await AppleHealthFood.shared.update(snapshot, userID: session.user.id) }
    }

    private func tab(
        _ tab: AppTab, path: Binding<[AppRoute]>, client: DashboardAPIClient, @ViewBuilder content: () -> some View
    ) -> some View {
        NavigationStack(path: path) {
            content().withAppDestinations(client: client)
        }
        .tabItem { tab.label }
        .tag(tab)
    }

    private var onboardedAt: Date? {
        DashboardFormatters.parseBackendDateTime(session.profile.onboardingCompletedAt)
    }

    private var reminderInputs: [String] {
        journalStore.snapshot.completions.filter(\.completed).map(\.journalDate).sorted()
            + [journalStore.snapshot.timezone ?? ""]
    }

    private var isPresentingElsewhere: Bool {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow)?
            .rootViewController?.presentedViewController != nil
    }

    #if DEBUG
    private func show(_ screen: String, client: DashboardAPIClient) async -> Bool {
        checkIn = nil
        dashboardPath = []
        switch screen {
        case "dashboard":
            selectedTab = .dashboard
        case "fitness":
            selectedTab = .fitness
        case "nutrition":
            selectedTab = .nutrition
        case "journal", "patterns":
            selectedTab = .insights
            insightsSegment = screen == "journal" ? .journal : .patterns
        case "check-in":
            checkIn = JournalCheckInSelection(day: JournalDay.previous(journalStore.today))
        case "workout":
            guard let latest = try? await client.loadDashboard().bundle.recentWorkouts.first else { return false }
            selectedTab = .dashboard
            dashboardPath = [.workout(latest.id)]
        default:
            guard !screen.contains("/"),
                  DetailResource(rawValue: screen) ?? DetailResource(rawValue: "metrics/\(screen)") != nil else { return false }
            selectedTab = .dashboard
            dashboardPath = [.metric(screen)]
        }
        return true
    }
    #endif

    private func presentCheckInIfNeeded() {
        #if DEBUG
        guard !ScreenTour.isRunning else { return }
        #endif
        let snapshot = journalStore.snapshot
        guard checkIn == nil, snapshot.catalogue != nil, snapshot.timezone != nil, !isPresentingElsewhere else { return }
        if notificationRouter.openRequested {
            notificationRouter.openRequested = false
            checkIn = JournalCheckInSelection(day: JournalCheckIn.reminderTarget(snapshot, today: journalStore.today))
            return
        }
        let key = "journalPrompted.\(session.user.id)"
        guard JournalCheckIn.shouldPrompt(snapshot, onboardedAt: onboardedAt,
                                          lastPromptDay: UserDefaults.standard.string(forKey: key)) else { return }
        UserDefaults.standard.set(journalStore.today, forKey: key)
        checkIn = JournalCheckInSelection(day: JournalDay.previous(journalStore.today))
    }
}

#Preview {
    AppShellView(authStore: AuthStore(), session: .preview)
}

extension AuthSession {
    static let preview = AuthSession(
        user: AuthUser(id: "preview", email: "preview@example.com", firstName: "Aryan", lastName: nil),
        healthConnection: HealthConnectionStatus(
            provider: "google_health",
            status: .connected,
            connectedAt: "2026-06-22T08:00:00Z",
            lastSyncAt: "2026-06-22T18:42:00Z"
        ),
        profile: AuthProfileStatus(onboardingCompletedAt: "2026-06-23T12:00:00Z", weatherEnabled: true)
    )
}

extension View {
    func withAppDestinations(client: DashboardAPIClient) -> some View {
        navigationDestination(for: AppRoute.self) { route in
            switch route {
            case .metric(let metric):
                metricDetail(metric, client: client)
            case .workout(let workoutID):
                WorkoutDetailView(workoutID: workoutID, client: client)
            }
        }
    }

    @ViewBuilder
    private func metricDetail(_ metric: String, client: DashboardAPIClient) -> some View {
        switch metric {
        case "strain": StrainDetailView(client: client)
        case "readiness": ReadinessDetailView(client: client)
        case "sleep": SleepDetailView(client: client)
        case "heart_rate_variability": HRVDetailView(client: client)
        case "resting_heart_rate": RestingHeartRateDetailView(client: client)
        case "skin_temperature_variation": SkinTemperatureVariationDetailView(client: client)
        case "oxygen_saturation": OxygenSaturationDetailView(client: client)
        case "respiratory_rate": RespiratoryRateDetailView(client: client)
        case "vo2_max": VO2MaxDetailView(client: client)
        case "heart_rate": HeartRateDetailView(client: client)
        case "steps": StepsDetailView(client: client)
        case "total_calories": CaloriesBurnedDetailView(client: client)
        case "distance": DistanceDetailView(client: client)
        default: EmptyView()
        }
    }
}
