import SwiftUI

extension HealthConnectionStatus {
    var device: DataSourceDevice? { provider.flatMap(DataSourceDevice.init(rawValue:)) }
    var activeDevice: DataSourceDevice? { status == .disconnected ? nil : device }
    var connectedDevice: DataSourceDevice? { status == .connected ? device : nil }
}

extension AuthStore {
    var connectedSession: AuthSession? {
        if case .authenticated(let session) = state { return session }
        return nil
    }

    func connect(_ device: DataSourceDevice) async -> String? {
        switch device {
        case .fitbit:
            let message = await connectFitbit()
            if let session = connectedSession, session.healthConnection.activeDevice == .fitbit {
                AppleHealthSync.shared.disable()
                AppleHealthFood.shared.turnOff(userID: session.user.id)
            }
            return message
        case .appleWatch:
            return await connectAppleWatch()
        }
    }

    func connectAppleWatch() async -> String? {
        guard AppleHealthSync.isAvailable else { return "Apple Health isn’t available on this device." }
        do {
            try await AppleHealthAccessPrompt.shared.request()
        } catch {
            return "Apple Health access couldn’t be requested. Try again."
        }
        do {
            let _: EmptyResponse = try await authenticatedJSON(
                path: "/connections/apple-health", method: "POST", body: [String: String]()
            )
            let session = try await refreshSession()
            AppleHealthSync.shared.enable(authStore: self, userID: session.user.id)
            return nil
        } catch {
            return "Apple Watch wasn’t connected. Check your connection and try again."
        }
    }

    func disconnect(_ device: DataSourceDevice) async -> String? {
        if device == .appleWatch {
            AppleHealthSync.shared.disable()
            if let userID = connectedSession?.user.id { AppleHealthFood.shared.turnOff(userID: userID) }
        }
        do {
            let body: [String: Bool] = device == .fitbit ? ["revoke": true] : [:]
            let _: EmptyResponse = try await authenticatedJSON(path: device.disconnectPath, method: "POST", body: body)
            try await refreshSession()
            return nil
        } catch {
            return "The connection couldn’t update. Check its status before trying again."
        }
    }
}

struct DeviceChoiceList: View {
    @Binding var selection: DataSourceDevice?
    var connected: DataSourceDevice?

    var body: some View {
        VStack(spacing: 12) {
            ForEach(DataSourceDevice.allCases) { device in
                Button { selection = device } label: { row(device) }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selection == device ? .isSelected : [])
                    .accessibilityValue(connected == device ? "Connected" : "")
            }
        }
    }

    private func row(_ device: DataSourceDevice) -> some View {
        let selected = selection == device
        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(device.title).font(.headline)
                Text(device.detail).secondaryNote(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                if connected == device {
                    Text("Connected").font(.caption.weight(.semibold)).foregroundStyle(HealthTheme.color(for: .positive).forText)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(selected ? .blue : .secondary)
                .accessibilityHidden(true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(selected ? Color.blue : Color.secondary.opacity(0.25), lineWidth: selected ? 2 : 1))
        .contentShape(RoundedRectangle(cornerRadius: 16))
    }
}

enum GoogleAccessCopy {
    static let title = "Google access has ended"
    static let message = "Allow it again to keep importing from Fitbit. Your saved data stays."
}

enum DeviceSwitchCopy {
    static func confirmation(from old: DataSourceDevice) -> String {
        let stop = old == .fitbit ? "Fitbit imports will stop and its Google access will be removed." : "Apple Watch imports will stop."
        return "\(stop) Your history stays. Scores recalibrate over a few weeks."
    }
}

struct DataSourcesView: View {
    @ObservedObject var authStore: AuthStore
    @ObservedObject var coordinator: AppSyncCoordinator
    @State private var selection: DataSourceDevice?
    @State private var confirmsSwitch = false
    @State private var confirmsDisconnect = false
    @State private var isUpdating = false
    @State private var errorMessage: String?
    @State private var needsNutritionAccess = false

    private var connection: HealthConnectionStatus? { authStore.connectedSession?.healthConnection }
    private var active: DataSourceDevice? { connection?.activeDevice }

    var body: some View {
        Form {
            Section {
                DeviceChoiceList(selection: $selection, connected: connection?.connectedDevice)
                    // The list rounds the row's corners, which would cut into the outer cards without the gap.
                    .listRowInsets(EdgeInsets(top: 12, leading: 0, bottom: 12, trailing: 0))
                    .listRowBackground(Color.clear)
            }

            if connection?.status == .errored {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(GoogleAccessCopy.title, systemImage: "exclamationmark.triangle").font(.headline)
                        Text(GoogleAccessCopy.message).secondaryNote(.subheadline)
                    }
                    .accessibilityElement(children: .combine)
                }
            }

            Section {
                if isUpdating {
                    ProgressView("Updating connection…")
                } else if let selection {
                    if selection == connection?.connectedDevice {
                        Button("Disconnect \(selection.shortName)", role: .destructive) { confirmsDisconnect = true }
                            .confirmationDialog(
                                "Disconnect \(selection.shortName)?",
                                isPresented: $confirmsDisconnect,
                                titleVisibility: .visible
                            ) {
                                Button("Disconnect \(selection.shortName)", role: .destructive) { Task { await disconnect(selection) } }
                            } message: {
                                Text("Scores pause until you connect a source. Saved data stays in your account.")
                            }
                    } else {
                        Button(selection == active ? "Allow Google access" : "Connect \(selection.shortName)") {
                            if let connected = connection?.connectedDevice, connected != selection {
                                confirmsSwitch = true
                            } else {
                                Task { await connect(selection) }
                            }
                        }
                        .confirmationDialog(
                            "Switch to \(selection.shortName)?",
                            isPresented: $confirmsSwitch,
                            titleVisibility: .visible
                        ) {
                            Button("Switch to \(selection.shortName)") { Task { await connect(selection) } }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            if let active { Text(DeviceSwitchCopy.confirmation(from: active)) }
                        }
                    }
                }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(Color.red.forText)
                        .accessibilityLabel("Connection error: \(errorMessage)")
                }
            }

            if let connected = connection?.connectedDevice, needsNutritionAccess {
                Section {
                    Button("Import food and water from \(connected == .fitbit ? "Google" : "Apple") Health") {
                        Task { await connect(connected) }
                    }
                    .disabled(isUpdating)
                }
            }

            if let connected = connection?.connectedDevice {
                NutritionSavingSection(device: connected, authStore: authStore, onUpdate: checkNutritionAccess).id(connected)
                Section("Sync") {
                    LabeledContent("Last synced", value: coordinator.lastSyncAt?.formatted(date: .abbreviated, time: .shortened) ?? "Not synced yet")
                    if let connected = DashboardFormatters.parseBackendDateTime(connection?.connectedAt) {
                        LabeledContent("Connected", value: connected.formatted(date: .abbreviated, time: .omitted))
                    }
                    if let message = coordinator.failureMessage { Text(message).foregroundStyle(.secondary) }
                    if let resumesAt = coordinator.importResumesAt {
                        Text("Continues at \(resumesAt.formatted(date: .omitted, time: .shortened)), or when you next open the app after that.")
                            .secondaryNote()
                    }
                    if active == .appleWatch && coordinator.appleHealthLooksEmpty {
                        Text("No Apple Watch data yet. Check access in Settings, Privacy & Security, Health, Conceptual Fitness.")
                            .secondaryNote()
                    }
                    Button(coordinator.isSyncing ? "Syncing…" : coordinator.importResumesAt != nil ? "Importing…" : "Sync now") {
                        Task { await coordinator.syncIfNeeded() }
                    }
                    .disabled(coordinator.isSyncing || coordinator.importResumesAt != nil)
                }
            }
        }
        .navigationTitle("Data sources")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if selection == nil { selection = active ?? connection?.device } }
        .task(id: connection) { await checkNutritionAccess() }
    }

    @MainActor private func connect(_ device: DataSourceDevice) async {
        guard !isUpdating else { return }
        isUpdating = true
        errorMessage = nil
        errorMessage = await authStore.connect(device)
        if let connection { coordinator.updateConnection(connection) }
        isUpdating = false
        await checkNutritionAccess()
        if errorMessage == nil { await coordinator.syncIfNeeded() }
    }

    @MainActor private func checkNutritionAccess() async {
        switch connection?.connectedDevice {
        case .fitbit: needsNutritionAccess = connection?.nutritionGranted == false
        case .appleWatch: needsNutritionAccess = await !AppleHealthSync.shared.nutritionWasRequested()
        case nil: needsNutritionAccess = false
        }
    }

    @MainActor private func disconnect(_ device: DataSourceDevice) async {
        isUpdating = true
        errorMessage = await authStore.disconnect(device)
        isUpdating = false
    }
}

struct ConnectSourceCard<Destination: View>: View {
    let connection: HealthConnectionStatus?
    @ViewBuilder let destination: () -> Destination

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: needsAttention ? "exclamationmark.triangle" : "link.badge.plus")
                .font(.headline)
            Text(message).secondaryNote(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            NavigationLink(needsAttention ? "Allow access" : "Choose a device", destination: destination)
                .buttonStyle(.borderedProminent)
                .tint(HealthTheme.whiteTextFill)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal)
        .accessibilityElement(children: .contain)
    }

    private var needsAttention: Bool { connection?.status == .errored }

    private var title: String { needsAttention ? GoogleAccessCopy.title : "Connect a source" }

    private var message: String {
        needsAttention ? GoogleAccessCopy.message : "Scores need an Apple Watch or Fitbit."
    }
}
