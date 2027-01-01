import SwiftUI

struct ProfileView: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ObservedObject var store: ProfileStore
    @ObservedObject var coordinator: AppSyncCoordinator
    @ObservedObject var authStore: AuthStore
    let userID: String
    var journalReminders: JournalReminders?
    @State private var confirmsSignOut = false
    @State private var connectionError: String?

    private var session: AuthSession? { authStore.connectedSession }

    private var displayName: String {
        let name = [session?.user.firstName, session?.user.lastName].compactMap { $0 }.joined(separator: " ")
        return name.isEmpty ? "Your account" : name
    }

    var body: some View {
        Form {
            Section {
                deviceHeader
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)

            if store.isLoading && store.profile == nil {
                Section { ProgressView("Loading profile…").accessibilityIdentifier("profile.loading") }
                    .listRowBackground(HealthTheme.card)
            }
            if let message = store.loadError {
                Section {
                    Text(message)
                    if store.profile != nil {
                        Text("Showing the last loaded details.").font(.footnote).foregroundStyle(HealthTheme.secondaryInk)
                    }
                    Button("Try again") { Task { await store.load() } }
                        .disabled(store.isLoading)
                }
                .listRowBackground(HealthTheme.card)
            }

            if let profile = store.profile {
                Section {
                    link("Personal details") { ProfileDetailsEditor(store: store, profile: profile, user: session?.user) }
                    link("Goals and sleep", value: profile.primaryGoal ?? "Not set") {
                        ProfileGoalsEditor(store: store, profile: profile)
                    }
                    link("Schedule and constraints") { ProfileConstraintsEditor(store: store, profile: profile) }
                    link("Units", value: profile.unitSystem.title) { ProfileUnitsEditor(store: store, profile: profile) }
                    link("Body measurements") { ProfileBodyEditor(store: store, profile: profile) }
                    link("Location and weather", value: profile.weatherEnabled ? "On" : "Off") {
                        ProfileWeatherEditor(store: store, profile: profile)
                    }
                }
                .listRowBackground(HealthTheme.card)
            }

            if let journalReminders {
                JournalReminderSection(reminders: journalReminders)
                    .listRowBackground(HealthTheme.card)
                    .tint(HealthTheme.color(for: .positive))
            }

            Section("Data") {
                link("Data sources", value: sourceTitle) {
                    DataSourcesView(authStore: authStore, coordinator: coordinator)
                }
                if let connectionError {
                    Text(connectionError).foregroundStyle(HealthTheme.color(for: .risk))
                    Button("Check connection again") { Task { await refreshConnection() } }
                }
                link("History import", value: historyTitle) {
                    ScrollView { HistoricalBackfillView(coordinator: coordinator).padding() }
                        .navigationTitle("History import")
                        .navigationBarTitleDisplayMode(.inline)
                        .refreshable { await coordinator.checkHistory() }
                }
            }
            .listRowBackground(HealthTheme.card)

            Section("Privacy and account") {
                link("Privacy and data") { ProfilePrivacyView() }
                link("Export your data") { AccountExportView(authStore: authStore, userID: userID) }
                    .accessibilityHint("Choose categories for a portable account archive")
                Button { confirmsSignOut = true } label: { row("Sign out") }
                NavigationLink { AccountDeletionView(authStore: authStore, userID: userID) } label: {
                    Text("Delete account").foregroundStyle(HealthTheme.color(for: .risk))
                }
                .accessibilityHint("Review permanent deletion and the 14-day recovery period")
            }
            .listRowBackground(HealthTheme.card)
        }
        .scrollContentBackground(.hidden)
        .background(HealthTheme.page)
        .tint(HealthTheme.ink)
        .navigationTitle("Profile")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await store.load()
            await coordinator.checkHistory()
            await refreshConnection()
        }
        .task {
            if !store.hasLoaded { await store.load() }
            await refreshConnection()
        }
        .confirmationDialog("Sign out of this device?", isPresented: $confirmsSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { Task { await authStore.signOut() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your account and saved health data will remain available when you sign in again.")
        }
    }

    private var sourceTitle: String {
        session?.healthConnection.activeDevice?.shortName ?? "Connect a source"
    }

    private var historyTitle: String {
        if coordinator.historyError != nil { return "Unavailable" }
        guard let history = coordinator.history else { return coordinator.historyLoaded ? "Not started" : "Checking" }
        if history.coverageState == "untracked" { return "Available" }
        if history.status == "failed" { return "Needs attention" }
        return history.status == "complete" ? "Complete" : "\(history.completedSources) of \(history.totalSources)"
    }

    private func link(
        _ title: String, value: String? = nil, @ViewBuilder destination: () -> some View
    ) -> some View {
        NavigationLink(destination: destination) { row(title, value: value) }
    }

    private func row(_ title: String, value: String? = nil) -> some View {
        AdaptiveStack(spacing: 12, largeSpacing: 0) {
            Text(title)
                .foregroundStyle(HealthTheme.ink)
            Spacer(minLength: typeSize.isAccessibilitySize ? 0 : 8)
            if let value {
                Text(value)
                    .font(.subheadline)
                    .foregroundStyle(HealthTheme.secondaryInk)
                    .lineLimit(1)
            }
        }
    }

    private static let headerHeight: CGFloat = 176

    private var deviceHeader: some View {
        let device = session?.healthConnection.activeDevice
        return VStack(alignment: .leading, spacing: 6) {
            Text(displayName)
                .scaledNumberFont(28, relativeTo: .title)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
            Spacer(minLength: 0)
            Text(deviceLine)
                .font(.subheadline.weight(.medium))
                .opacity(0.82)
            Text(statusTitle)
                .font(.caption.weight(.bold))
                .foregroundStyle(statusColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(statusColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .foregroundStyle(.white)
        .padding(20)
        .frame(maxWidth: 220, alignment: .leading)
        .frame(maxWidth: .infinity, minHeight: Self.headerHeight, alignment: .topLeading)
        .background {
            LinearGradient(
                colors: [Color(hex: 0x232A3D), Color(hex: 0x141824), Color(hex: 0x0C0E15)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            ZStack {
                Circle()
                    .fill(RadialGradient(
                        colors: [Color(hex: 0x9FB2E8).opacity(0.30), Color(hex: 0x9FB2E8).opacity(0)],
                        center: .center, startRadius: 0, endRadius: 110
                    ))
                    .frame(width: 220, height: 220)
                    .offset(y: -6)
                Ellipse()
                    .fill(RadialGradient(
                        colors: [.black.opacity(0.55), .black.opacity(0)],
                        center: .center, startRadius: 0, endRadius: 58
                    ))
                    .frame(width: 116, height: 18)
                    .offset(y: 70)
                if let device, let still = UIImage(named: "DeviceStill-\(device.rawValue)") {
                    Image(uiImage: still)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 124, height: 132)
                } else {
                    Image(systemName: "applewatch")
                        .font(.system(size: 72, weight: .light))
                        .foregroundStyle(.white.opacity(0.86))
                }
            }
            .frame(width: 150, height: Self.headerHeight)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            .padding(.trailing, 14)
            .accessibilityHidden(true)
        }
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private var deviceLine: String {
        if coordinator.importResumesAt != nil { return "\(sourceTitle) · Importing" }
        guard session?.healthConnection.status == .connected, let synced = coordinator.lastSyncAt else { return sourceTitle }
        return "\(sourceTitle) · Synced \(synced.formatted(date: .omitted, time: .shortened))"
    }

    private var statusTitle: String {
        switch session?.healthConnection.status {
        case .connected: "Connected"
        case .errored: "Needs attention"
        case .disconnected: "Not connected"
        case nil: "Status unavailable"
        }
    }

    private var statusColor: Color {
        switch session?.healthConnection.status {
        case .connected: Color(hex: 0x6FE0A2)
        case .errored: Color(hex: 0xF0A840)
        default: Color(hex: 0xA4A9B4)
        }
    }

    @MainActor private func refreshConnection() async {
        do {
            try await authStore.refreshSession()
            connectionError = nil
        } catch {
            store.logFailure("connection status", error: error)
            connectionError = "Connection status couldn’t load. Check your connection and try again."
        }
    }
}

private struct ProfilePrivacyView: View {
    var body: some View {
        Form {
            Section("Your health data") {
                Text("Apple Health and Fitbit access are read-only. Disconnecting stops future imports; it does not erase records already saved in your account.")
                Text("Your account stores imported health data, food and water, workouts, journal entries, derived scores, and your profile preferences. Your food, water, daily briefs and unfinished workout drafts may also be stored on this device. Daily notes sync to your account and are encrypted when stored on the server.")
            }
            Section("Food search and scanning") {
                Text("Searching for a food sends the words you typed to your account’s server, which looks them up in USDA FoodData Central without saying who asked. The search also goes from this device straight to Open Food Facts, along with the barcode of any packaged food you open or scan, so Open Food Facts can see your IP address.")
                Text("Pictures of nutrition labels are read on this iPhone. They are never kept or sent anywhere.")
            }
            Section("Location") {
                Text("Location supports local weather. You can turn weather off, choose a timezone manually, or change the app’s location permission in iOS Settings.")
            }
            Section("Export and deletion") {
                Text("Export lets you choose categories for a machine-readable archive. Export and account deletion require Face ID or device passcode confirmation on a supported iPhone.")
                Text("Deleting your account immediately suspends access and stops imports. You can restore it for 14 days by signing in the same way; after that, application data is permanently erased.")
                Text("Infrastructure backup retention is managed separately and is not available in the app. Files you save or share outside the app remain under your control.")
            }
        }
        .navigationTitle("Privacy and data")
        .navigationBarTitleDisplayMode(.inline)
    }
}
