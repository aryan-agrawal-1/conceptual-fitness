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
    let nutritionStore: NutritionStore?
    let openNutrition: () -> Void
    private let loadsLiveData: Bool

    @StateObject private var loadStore: DashboardLoadStore
    @State private var weather = WeatherData.labOverride ?? .fallback
    @State private var showsLocation = false
    @State private var dashboardFailureMessage: String?
    @State private var isPullRefreshing = false
    @State private var isScrolled = false
    @State private var skyBehindBar = true
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize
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
        nutritionStore: NutritionStore? = nil,
        openNutrition: @escaping () -> Void = {},
        previewLoadState: AsyncLoadState<DashboardData>? = nil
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
        self.nutritionStore = nutritionStore
        self.openNutrition = openNutrition
        self.loadsLiveData = previewLoadState == nil
        _loadStore = StateObject(wrappedValue: DashboardLoadStore(
            state: previewLoadState ?? Self.cachedLoadState(client: client, insightProvider: insightProvider)
        ))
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
                        inlineNotice(failureMessage, actionTitle: "Retry", hint: "Attempts the health data refresh again") {
                            await syncCoordinator.syncIfNeeded()
                        }
                    }
                    if let dashboardFailureMessage {
                        inlineNotice(dashboardFailureMessage, actionTitle: "Reload", hint: "Loads the latest dashboard data again") {
                            await reload()
                        }
                    }
                    if let nutritionStore {
                        NutritionDashboardCard(store: nutritionStore, open: openNutrition)
                            .padding(.horizontal, 20)
                    }
                    content
                }
                .padding(.bottom, 32)
            }
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > 0.5 } action: { _, scrolled in
                withAnimation(.easeInOut(duration: 0.35)) { isScrolled = scrolled }
            }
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
                    }
                } label: {
                    Image(systemName: "person.crop.circle").foregroundStyle(barIconColor)
                }
                .accessibilityLabel("Profile")
            }
            ToolbarItem(placement: .principal) {
                HStack(spacing: 6) {
                    if (syncCoordinator.isSyncing || syncCoordinator.importResumesAt != nil) && !isPullRefreshing {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Syncing health data")
                    }
                    Text(lastSyncedTitle)
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(barTextColor)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
            }
            #if DEBUG
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showsWeatherLab = true
                } label: {
                    Image(systemName: "slider.horizontal.3").foregroundStyle(barIconColor)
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

    private var loadState: AsyncLoadState<DashboardData> {
        get { loadStore.state }
        nonmutating set { loadStore.state = newValue }
    }

    private var loadedData: DashboardData? {
        if case .loaded(let data) = loadState { return data }
        return nil
    }

    private static func cachedLoadState(
        client: DashboardAPIClient, insightProvider: DailyInsightProvider
    ) -> AsyncLoadState<DashboardData> {
        let now = Date()
        guard let cached = client.cachedDashboard(now: now) else { return .loading }
        return .loaded(DashboardData(
            cached, dailyBrief: insightProvider.cachedDailyBrief(for: cached.bundle.snapshot, now: now)
        ))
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
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Text(greeting)
                    .font(.system(.largeTitle, design: .rounded, weight: .bold))
                    .foregroundStyle(heroTextColor)
                    .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                    .minimumScaleFactor(0.76)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Spacer()

                if usesWeatherBackground {
                    WeatherStatusChip(
                        title: weather.locationName ?? "Weather preview",
                        systemImage: locationProvider.location == nil ? "location.slash" : "location.fill",
                        color: colorScheme == .dark ? heroTextColor : .primary.opacity(0.76),
                        isPresented: $showsLocation
                    )
                }
            }
            .padding(.top, 42)

            if let heroBriefText {
                Text(heroBriefText)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(heroTextColor.opacity(0.78))
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 5)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Spacer(minLength: 18)

            switch loadState {
            case .loaded(let data):
                DailyBriefCard(data: data, isSyncing: syncCoordinator.isSyncing || syncCoordinator.importResumesAt != nil, isStale: dashboardFailureMessage != nil || syncCoordinator.failureMessage != nil)
            case .loading:
                DailyBriefSkeleton()
            case .failed:
                EmptyView()
            }
        }
        .padding(.horizontal, 20)
        .frame(minHeight: heroHeight, alignment: .top)
        .background {
            if usesWeatherBackground {
                GeometryReader { proxy in
                    WeatherBackgroundView(
                        weather: weather,
                        debugOptions: WeatherData.labOverride == nil ? .live : WeatherDebugOptions(useWeatherDateForTime: true)
                    )
                    .frame(height: proxy.size.height + Self.skyOverscroll)
                    .offset(y: -Self.skyOverscroll)
                }
            }
        }
        .onGeometryChange(for: Bool.self) {
            // A long pull to refresh drags the top of the sky below the bar.
            let frame = $0.frame(in: .global)
            return frame.maxY > 84 && frame.minY - Self.skyOverscroll < 84
        } action: { skyBehindBar = $0 }
    }

    private nonisolated static let skyOverscroll: CGFloat = 320

    @ViewBuilder
    private var content: some View {
        switch loadState {
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.top, 12)
        case .failed(let message):
            DetailErrorPanel(title: "Dashboard unavailable", message: message) {
                Task { await reload() }
            }
            .padding(.horizontal, 20)

        case .loaded(let data):
            VStack(spacing: 28) {
                RecentWorkoutsSection(workouts: data.workouts)
                HealthMetricsSection(items: MetricCardItem.items(from: data, units: units))
            }
            .padding(.horizontal, 20)
        }
    }

    private var heroBriefText: String? {
        switch loadState {
        case .loaded(let data):
            return data.dailyBrief
        case .loading:
            return client.userID.flatMap { insightProvider.cachedDailyBriefForCurrentSlot(userID: $0) }
        case .failed:
            return nil
        }
    }

    private var heroHeight: CGFloat {
        switch loadState {
        case .loaded(let data):
            let isYesterday = data.dateContext == .yesterday
            if heroBriefText != nil { return isYesterday ? 464 : 444 }
            if usesWeatherBackground { return isYesterday ? 330 : 304 }
            return isYesterday ? 294 : 268
        case .loading, .failed:
            return 444
        }
    }

    private var greeting: String {
        let base: String
        switch Calendar.current.component(.hour, from: Date()) {
        case 4..<12: base = "Good morning"
        case 12..<18: base = "Good afternoon"
        default: base = "Good evening"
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
        return weather.isDay || weather.isNearSunriseOrSunset ? Color.black.opacity(0.84) : Color.white
    }

    /// From iOS 26 the system shades the bar in the page colour as soon as the page scrolls, which hides the sky.
    private var barTextColor: Color {
        if #available(iOS 26, *), isScrolled { return HealthTheme.ink }
        return skyBehindBar ? heroTextColor : HealthTheme.ink
    }

    private var barIconColor: Color {
        usesWeatherBackground && skyBehindBar ? barTextColor : HealthTheme.color(for: .activity)
    }

    private var usesWeatherBackground: Bool {
        weatherEnabled && (!loadsLiveData || locationProvider.isAuthorized)
    }

    @MainActor
    private func reload() async {
        reloadRevision += 1
        let revision = reloadRevision
        let hadLoadedData = loadedData != nil
        if !hadLoadedData { loadState = .loading }

        do {
            let now = Date()
            let displayBundle = try await client.loadDashboard(now: now)
            let bundle = displayBundle.bundle
            guard revision == reloadRevision, !Task.isCancelled else { return }
            var data = DashboardData(displayBundle, dailyBrief: nil)
            if let previous = loadedData?.snapshot, previous.userID == bundle.snapshot.userID, previous.date == bundle.snapshot.date {
                data.dailyBrief = insightProvider.missingScoreBrief(for: bundle.snapshot) ?? loadedData?.dailyBrief
            }
            loadState = .loaded(data)
            syncCoordinator.updateFromDashboard(data)
            dashboardFailureMessage = nil
            let dailyBrief = await insightProvider.dailyBrief(for: bundle, now: now)
            guard revision == reloadRevision, !Task.isCancelled,
                  var current = loadedData,
                  let dailyBrief, dailyBrief != current.dailyBrief else { return }
            current.dailyBrief = dailyBrief
            loadState = .loaded(current)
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
    }

    private var lastSyncedTitle: String {
        if syncCoordinator.isSyncing { return "Syncing" }
        if syncCoordinator.importResumesAt != nil { return "Importing" }
        let syncedAt = loadedData?.lastSyncAt ?? syncCoordinator.lastSyncAt
        return "Synced \(syncedAt.map(DashboardFormatters.lastSyncedTime.string) ?? "--:--")"
    }
}

@MainActor
private final class DashboardLoadStore: ObservableObject {
    @Published var state: AsyncLoadState<DashboardData>

    init(state: AsyncLoadState<DashboardData>) {
        self.state = state
    }
}

private extension DashboardData {
    init(_ display: DashboardDisplayBundle, dailyBrief: String?) {
        self.init(
            snapshot: display.bundle.snapshot,
            metricSummaries: display.bundle.metricSummaries,
            workouts: display.bundle.recentWorkouts,
            connections: display.bundle.connections,
            dateContext: display.dateContext,
            dailyBrief: dailyBrief
        )
    }
}

#Preview("Live") {
    DashboardView.preview(loadState: nil)
}

#Preview("AI insights") {
    DashboardView.preview(loadState: .loaded(.sample))
}

#Preview("No AI") {
    DashboardView.preview(loadState: .loaded(.previewWithoutInsights()))
}

#Preview("No AI, no location") {
    DashboardView.preview(loadState: .loaded(.previewWithoutInsights()), weatherEnabled: false)
}

extension DashboardView {
    static func preview(
        loadState: AsyncLoadState<DashboardData>?,
        weatherEnabled: Bool = true
    ) -> some View {
        NavigationStack {
            DashboardView(
                client: DashboardAPIClient(),
                syncCoordinator: AppSyncCoordinator(client: DashboardAPIClient()),
                weatherProvider: WeatherProvider(),
                locationProvider: LocationProvider(),
                insightProvider: DailyInsightProvider(),
                firstName: "Aryan",
                weatherEnabled: weatherEnabled,
                previewLoadState: loadState
            )
        }
    }
}
