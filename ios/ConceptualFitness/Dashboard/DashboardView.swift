import SwiftUI

struct DashboardView: View {
    @Environment(\.profileUnits) private var units
    let client: DashboardAPIClient
    @ObservedObject var syncCoordinator: AppSyncCoordinator
    let weatherProvider: WeatherProvider
    @ObservedObject var locationProvider: LocationProvider
    let insightProvider: DailyInsightProvider
    let firstName: String?
    let weatherEnabled: Bool
    let profileStore: ProfileStore?
    let journalReminders: JournalReminders?
    private let loadsLiveData: Bool
    private let greetingOverride: String?

    @StateObject private var loadStore: DashboardLoadStore
    @State private var weather = WeatherData.labOverride ?? .fallback
    @State private var weatherStatus = "Weather preview"
    @State private var showsLocation = false
    @State private var dashboardFailureMessage: String?
    @State private var isPullRefreshing = false
    @State private var skyBehindBar = true
    @State private var reloadRevision = 0
    #if DEBUG
    @State private var showsWeatherLab = false
    #endif

    init(
        client: DashboardAPIClient,
        syncCoordinator: AppSyncCoordinator,
        weatherProvider: WeatherProvider,
        locationProvider: LocationProvider,
        insightProvider: DailyInsightProvider,
        firstName: String?,
        weatherEnabled: Bool,
        profileStore: ProfileStore? = nil,
        journalReminders: JournalReminders? = nil,
        previewLoadState: DashboardLoadState? = nil,
        previewWeather: WeatherData = .fallback,
        greetingOverride: String? = nil
    ) {
        self.client = client
        self.syncCoordinator = syncCoordinator
        self.weatherProvider = weatherProvider
        self.locationProvider = locationProvider
        self.insightProvider = insightProvider
        self.firstName = firstName
        self.weatherEnabled = weatherEnabled
        self.profileStore = profileStore
        self.journalReminders = journalReminders
        self.loadsLiveData = previewLoadState == nil
        self.greetingOverride = greetingOverride
        _loadStore = StateObject(wrappedValue: DashboardLoadStore(
            state: previewLoadState ?? Self.cachedLoadState(client: client, insightProvider: insightProvider)
        ))
        _weather = State(initialValue: previewWeather)
    }

    var body: some View {
        ZStack {
            AppBackground()

            ScrollView {
                LazyVStack(spacing: 24) {
                    hero
                    if loadsLiveData, !syncCoordinator.hasActiveSource, let authStore = client.authStore {
                        ConnectSourceCard(connection: syncCoordinator.connection) {
                            DataSourcesView(authStore: authStore, coordinator: syncCoordinator)
                        }
                    }
                    if let failureMessage = syncCoordinator.failureMessage {
                        syncFailureCard(failureMessage)
                    }
                    if let dashboardFailureMessage {
                        dashboardFailureCard(dashboardFailureMessage)
                    }
                    content
                }
                .padding(.bottom, 32)
            }
            .scrollIndicators(.hidden)
            .refreshable {
                if loadsLiveData {
                    isPullRefreshing = true
                    defer { isPullRefreshing = false }
                    await syncCoordinator.syncIfNeeded()
                    await reload()
                }
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                NavigationLink {
                    if let profileStore, let authStore = client.authStore, let userID = client.userID {
                        ProfileView(store: profileStore, coordinator: syncCoordinator, authStore: authStore, userID: userID,
                                    journalReminders: journalReminders)
                    } else {
                        HistoricalBackfillView(coordinator: syncCoordinator, expanded: true)
                            .padding().navigationTitle("Profile")
                    }
                } label: { Image(systemName: "person.crop.circle") }
                .accessibilityLabel("Profile")
            }
            ToolbarItem(placement: .principal) {
                HStack(spacing: 6) {
                    if syncCoordinator.isSyncing && !isPullRefreshing {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Syncing health data")
                    }
                    Text(lastSyncedTitle)
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(skyBehindBar ? heroTextColor : HealthTheme.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
            }
            #if DEBUG
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showsWeatherLab = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .accessibilityLabel("Weather Lab")
            }
            #endif
        }
        #if DEBUG
        .sheet(isPresented: $showsWeatherLab) {
            NavigationStack {
                WeatherBackgroundDebugControlsView()
                    .navigationTitle("Weather Lab")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Done") {
                                showsWeatherLab = false
                            }
                        }
                    }
            }
        }
        #endif
        .toolbarBackground(.hidden, for: .navigationBar)
        .task {
            guard loadsLiveData else { return }
            await reload()
        }
        .task(id: locationProvider.revision) {
            if loadsLiveData && weatherEnabled {
                await reloadWeather()
            }
        }
        .task(id: weatherEnabled) {
            guard loadsLiveData else { return }
            guard weatherEnabled else {
                locationProvider.stopLocationRequests()
                return
            }
            locationProvider.requestLocation()
            await reloadWeather()
        }
        .onChange(of: syncCoordinator.refreshToken) { _, _ in
            guard loadsLiveData, !isPullRefreshing else { return }
            Task {
                await reload()
            }
        }
    }

    private var loadState: DashboardLoadState {
        get { loadStore.state }
        nonmutating set { loadStore.state = newValue }
    }

    private static func cachedLoadState(
        client: DashboardAPIClient, insightProvider: DailyInsightProvider
    ) -> DashboardLoadState {
        let now = Date()
        guard let cached = client.cachedDashboard(now: now) else { return .loading }
        return .loaded(DashboardData(
            cached, dailyBrief: insightProvider.cachedDailyBrief(for: cached.bundle.snapshot, now: now)
        ))
    }

    private func syncFailureCard(_ message: String) -> some View {
        inlineNotice(message, actionTitle: "Retry", hint: "Attempts the health data refresh again") {
            await syncCoordinator.retry()
        }
    }

    private func dashboardFailureCard(_ message: String) -> some View {
        inlineNotice(message, actionTitle: "Reload", hint: "Loads the latest dashboard data again") {
            await reload()
        }
    }

    private func inlineNotice(
        _ message: String,
        actionTitle: String,
        hint: String,
        action: @escaping () async -> Void
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(message)
                .font(.footnote)
                .foregroundStyle(HealthTheme.secondaryInk)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(actionTitle) {
                Task { await action() }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(HealthTheme.ink)
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityHint(hint)
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.vertical, 4)
        .panelSurface(cornerRadius: 16)
        .padding(.horizontal, 20)
        .accessibilityElement(children: .contain)
    }

    private var hero: some View {
        ZStack(alignment: .top) {
            if usesWeatherBackground {
                WeatherBackgroundView(
                    weather: weather,
                    debugOptions: WeatherData.labOverride == nil ? .live : WeatherDebugOptions(useWeatherDateForTime: true)
                )
                    .frame(height: heroHeight + Self.skyOverscroll)
                    .offset(y: -Self.skyOverscroll)
                    .frame(height: heroHeight, alignment: .top)
            } else {
                Color.clear
                    .frame(height: heroHeight)
            }

            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    Text(greeting)
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .foregroundStyle(heroTextColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.76)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Spacer()

                    if usesWeatherBackground {
                        WeatherStatusChip(
                            title: weather.locationName ?? weatherStatus,
                            systemImage: locationProvider.location == nil ? "location.slash" : "location.fill",
                            isPresented: $showsLocation
                        )
                    }
                }
                .padding(.top, 42)

                if let heroBriefText {
                    Text(heroBriefText)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(heroTextColor.opacity(0.78))
                        .lineLimit(5)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Spacer(minLength: 18)

                switch loadState {
                case .loaded(let data):
                    DailyBriefCard(data: data, isSyncing: syncCoordinator.isSyncing, isStale: dashboardFailureMessage != nil || syncCoordinator.failureMessage != nil)
                case .loading:
                    DailyBriefSkeleton()
                case .failed:
                    EmptyView()
                }
            }
            .padding(.horizontal, 20)
        }
        .frame(height: heroHeight)
        .onGeometryChange(for: Bool.self) { $0.frame(in: .global).maxY > 110 } action: { skyBehindBar = $0 }
    }

    private static let skyOverscroll: CGFloat = 320

    @ViewBuilder
    private var content: some View {
        switch loadState {
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.top, 12)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 12) {
                Text("Dashboard unavailable")
                    .font(.headline)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Try again") {
                    Task { await reload() }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityHint("Loads the latest dashboard data again")
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panelSurface(cornerRadius: 20)
            .padding(.horizontal, 20)

        case .loaded(let data):
            dashboardSections(data: data)
        }
    }

    private var previewData: DashboardData {
        DashboardData.preview(
            dailyBrief: insightProvider.previewDailyBrief()
        )
    }

    private var heroBriefText: String? {
        switch loadState {
        case .loaded(let data):
            return data.dailyBrief?.nonEmptyDashboardText
        case .loading:
            return client.userID.flatMap { insightProvider.cachedDailyBriefForCurrentSlot(userID: $0) }?.nonEmptyDashboardText
        case .failed:
            return nil
        }
    }

    private var heroHeight: CGFloat {
        switch loadState {
        case .loaded(let data) where !data.hasDailyBriefText:
            if usesWeatherBackground {
                return data.dateContext == .yesterday ? 330 : 304
            }
            return data.dateContext == .yesterday ? 294 : 268
        case .loaded(let data) where data.dateContext == .yesterday:
            return 464
        default:
            return 444
        }
    }

    private func dashboardSections(data: DashboardData) -> some View {
        VStack(spacing: 28) {
            RecentWorkoutsSection(workouts: data.workouts)
            HealthMetricsSection(items: MetricCardItem.items(from: data, units: units))
        }
        .padding(.horizontal, 20)
    }

    private var greeting: String {
        if let greetingOverride {
            return greetingOverride
        }

        let hour = Calendar.current.component(.hour, from: Date())
        let base: String
        if hour >= 4 && hour < 12 {
            base = "Good morning"
        } else if hour >= 12 && hour < 18 {
            base = "Good afternoon"
        } else {
            base = "Good evening"
        }
        guard let firstName = firstName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !firstName.isEmpty
        else {
            return base
        }
        return "\(base), \(firstName)"
    }

    private var heroTextColor: Color {
        guard usesWeatherBackground else { return HealthTheme.ink }
        return weather.isDay || weather.scene == .sunrise || weather.scene == .sunset ? Color.black.opacity(0.84) : Color.white
    }

    private var usesWeatherBackground: Bool {
        weatherEnabled
            && (!loadsLiveData || locationProvider.authorizationStatus == .authorizedWhenInUse
                || locationProvider.authorizationStatus == .authorizedAlways)
    }

    @MainActor
    private func reload() async {
        reloadRevision += 1
        let revision = reloadRevision
        let hadLoadedData: Bool
        if case .loaded = loadState {
            hadLoadedData = true
        } else {
            hadLoadedData = false
            loadState = .loading
        }

        do {
            let now = Date()
            let displayBundle = try await client.loadDashboard(now: now)
            let bundle = displayBundle.bundle
            guard revision == reloadRevision, !Task.isCancelled else { return }
            let previousBrief: String?
            if case .loaded(let previous) = loadState,
               previous.snapshot.userID == bundle.snapshot.userID,
               previous.snapshot.date == bundle.snapshot.date {
                previousBrief = insightProvider.missingScoreBrief(for: bundle.snapshot) ?? previous.dailyBrief
            } else {
                previousBrief = nil
            }
            loadState = .loaded(DashboardData(displayBundle, dailyBrief: previousBrief))
            if case .loaded(let data) = loadState {
                syncCoordinator.updateFromDashboard(data)
            }
            dashboardFailureMessage = nil
            let dailyBrief = await insightProvider.dailyBrief(for: bundle, now: now)
            guard revision == reloadRevision, !Task.isCancelled,
                  case .loaded(var data) = loadState,
                  let dailyBrief, dailyBrief != data.dailyBrief else { return }
            data.dailyBrief = dailyBrief
            loadState = .loaded(data)
        } catch {
            guard revision == reloadRevision, !Task.isCancelled else { return }
            print("Dashboard reload failed: \(String(describing: type(of: error)))")
            if !hadLoadedData {
                loadState = .failed("Your latest health data couldn’t be loaded. Check your connection and try again.")
            } else {
                dashboardFailureMessage = "Dashboard refresh failed. Displayed values may be out of date."
            }
        }
    }

    @MainActor
    private func reloadWeather() async {
        let next = await weatherProvider.weather(for: locationProvider.location, locationName: locationProvider.locationName)
        weather = WeatherData.labOverride ?? next
        weatherStatus = next.locationName ?? "Weather preview"
    }

    private var lastSyncedTitle: String {
        if syncCoordinator.isSyncing {
            return "Syncing"
        }
        return "Synced \(lastSyncedTime ?? "--:--")"
    }

    private var lastSyncedTime: String? {
        displayedLastSyncAt.map(DashboardFormatters.lastSyncedTime.string)
    }

    private var displayedLastSyncAt: Date? {
        switch loadState {
        case .loaded(let data):
            return data.lastSyncAt ?? syncCoordinator.lastSyncAt
        case .loading:
            return syncCoordinator.lastSyncAt
        case .failed:
            return syncCoordinator.lastSyncAt
        }
    }
}

enum DashboardLoadState {
    case loading
    case loaded(DashboardData)
    case failed(String)
}

@MainActor
private final class DashboardLoadStore: ObservableObject {
    @Published var state: DashboardLoadState

    init(state: DashboardLoadState) {
        self.state = state
    }
}

private extension DashboardData {
    init(_ display: DashboardDisplayBundle, dailyBrief: String?) {
        self.init(
            snapshot: display.bundle.snapshot,
            metricSummaries: display.bundle.metricSummaries,
            workouts: display.bundle.recentWorkouts,
            vo2Max: display.bundle.vo2Max,
            connections: display.bundle.connections,
            syncStatus: display.bundle.syncStatus,
            dateContext: display.dateContext,
            dailyBrief: dailyBrief,
            aiDebugStatus: nil
        )
    }

    var hasDailyBriefText: Bool {
        dailyBrief?.nonEmptyDashboardText != nil
    }
}

#Preview {
    NavigationStack {
        DashboardView(
            client: DashboardAPIClient(),
            syncCoordinator: AppSyncCoordinator(client: DashboardAPIClient()),
            weatherProvider: WeatherProvider(),
            locationProvider: LocationProvider(),
            insightProvider: DailyInsightProvider(),
            firstName: "Aryan",
            weatherEnabled: true
        )
    }
}

#Preview("Dashboard - AI insights") {
    NavigationStack {
        DashboardView(
            client: DashboardAPIClient(),
            syncCoordinator: AppSyncCoordinator(client: DashboardAPIClient()),
            weatherProvider: WeatherProvider(),
            locationProvider: LocationProvider(),
            insightProvider: DailyInsightProvider(),
            firstName: "Aryan",
            weatherEnabled: true,
            previewLoadState: .loaded(.sample),
            greetingOverride: "Good evening, Aryan"
        )
    }
}

#Preview("Dashboard - no AI") {
    NavigationStack {
        DashboardView(
            client: DashboardAPIClient(),
            syncCoordinator: AppSyncCoordinator(client: DashboardAPIClient()),
            weatherProvider: WeatherProvider(),
            locationProvider: LocationProvider(),
            insightProvider: DailyInsightProvider(),
            firstName: "Aryan",
            weatherEnabled: true,
            previewLoadState: .loaded(.previewWithoutInsights()),
            greetingOverride: "Good evening, Aryan"
        )
    }
}

#Preview("Dashboard - no AI, no location") {
    NavigationStack {
        DashboardView(
            client: DashboardAPIClient(),
            syncCoordinator: AppSyncCoordinator(client: DashboardAPIClient()),
            weatherProvider: WeatherProvider(),
            locationProvider: LocationProvider(),
            insightProvider: DailyInsightProvider(),
            firstName: "Aryan",
            weatherEnabled: false,
            previewLoadState: .loaded(.previewWithoutInsights()),
            greetingOverride: "Good evening, Aryan"
        )
    }
}
