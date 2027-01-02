import OSLog
import SwiftUI

struct NutritionSavingStatus: Decodable, Equatable {
    var enabled = false
    var needsPermission = false
    var waiting = 0
    var refused = 0

    enum CodingKeys: String, CodingKey {
        case enabled, waiting, refused
        case needsPermission = "needs_permission"
    }
}

/// Turns on saving food and water to the connected source, which asks for its permission only then.
@MainActor
final class NutritionSaving: ObservableObject {
    @Published private(set) var status: NutritionSavingStatus?
    @Published private(set) var isUpdating = false
    @Published private(set) var message: String?

    private let authStore: AuthStore
    private let appleHealth: AppleHealthFood
    private let allowGoogle: @MainActor () async -> String?
    private let logger = Logger(subsystem: "ConceptualFitness", category: "NutritionSaving")
    private static let path = "/connections/nutrition-saving"

    init(authStore: AuthStore, appleHealth: AppleHealthFood? = nil, allowGoogle: (@MainActor () async -> String?)? = nil) {
        self.authStore = authStore
        self.appleHealth = appleHealth ?? .shared
        self.allowGoogle = allowGoogle ?? { await authStore.connectFitbit(savesNutrition: true) }
    }

    func load(_ device: DataSourceDevice) async {
        guard let userID = authStore.connectedSession?.user.id else { return }
        if device == .appleWatch {
            let isOn = appleHealth.isOn(userID: userID)
            status = NutritionSavingStatus(enabled: isOn, needsPermission: isOn && !appleHealth.hasPermission)
            return
        }
        do {
            status = try await authStore.authenticatedRequest(path: Self.path)
            message = nil
        } catch is CancellationError {
        } catch {
            fail("This setting couldn’t load. Check your connection and try again.", error)
        }
    }

    func set(_ enabled: Bool, for device: DataSourceDevice) async {
        guard !isUpdating, let userID = authStore.connectedSession?.user.id else { return }
        isUpdating = true
        message = nil
        defer { isUpdating = false }
        do {
            if device == .appleWatch {
                try await setAppleHealth(enabled, userID: userID)
            } else {
                try await setGoogle(enabled)
            }
        } catch {
            fail("This setting couldn’t change. Check your connection and try again.", error)
        }
    }

    private func setGoogle(_ enabled: Bool) async throws {
        do {
            status = try await send(enabled)
        } catch let error as HTTPResponseError where error.code == "google_permission_needed" {
            message = await allowGoogle()
            let updated: NutritionSavingStatus = try await authStore.authenticatedRequest(path: Self.path)
            status = updated
            if message == nil, !updated.enabled || updated.needsPermission {
                message = "Google Health wasn’t given permission to save food and water."
            }
        }
    }

    private func setAppleHealth(_ enabled: Bool, userID: String) async throws {
        if enabled {
            guard try await appleHealth.askForPermission() else {
                message = "Allow saving in Settings, Privacy & Security, Health, Conceptual Fitness."
                return
            }
            // The server needs to know, so that these entries don’t count twice if Google sends them back.
            _ = try await send(true)
            appleHealth.turnOn(userID: userID)
            await appleHealth.saveWaiting(userID: userID)
        } else {
            _ = try await send(false)
            appleHealth.turnOff(userID: userID)
        }
        status = NutritionSavingStatus(enabled: enabled)
    }

    private func send(_ enabled: Bool) async throws -> NutritionSavingStatus {
        try await authStore.authenticatedJSON(path: Self.path, method: "POST", body: ["enabled": enabled])
    }

    private func fail(_ text: String, _ error: Error) {
        message = text
        logger.error("Nutrition saving request failed; status=\(InsightsConnection.status(error))")
    }
}

struct NutritionSavingSection: View {
    let device: DataSourceDevice
    /// Apple Health asks to read and save together, so this can change what may be imported too.
    let onUpdate: () async -> Void
    @StateObject private var saving: NutritionSaving

    init(device: DataSourceDevice, authStore: AuthStore, onUpdate: @escaping () async -> Void) {
        self.device = device
        self.onUpdate = onUpdate
        _saving = StateObject(wrappedValue: NutritionSaving(authStore: authStore))
    }

    private var platform: String { device == .fitbit ? "Google Health" : "Apple Health" }

    var body: some View {
        Section {
            if saving.isUpdating {
                HStack {
                    Text("Save food and water to \(platform)")
                        .foregroundStyle(.secondary)
                    Spacer()
                    ProgressView()
                        .accessibilityLabel("Updating")
                }
            } else {
                Toggle("Save food and water to \(platform)", isOn: Binding(
                    get: { saving.status?.enabled ?? false },
                    set: set
                ))
                .disabled(saving.status == nil)
            }
            if !saving.isUpdating, let status = saving.status {
                if status.needsPermission {
                    Text("\(platform) needs your permission to save food and water.").secondaryNote(.subheadline)
                    Button("Allow saving") { set(true) }
                } else if status.waiting > 0 {
                    Text(status.waiting == 1 ? "1 entry is waiting to save." : "\(status.waiting) entries are waiting to save.")
                        .secondaryNote(.subheadline)
                    Button("Save now") { set(true) }
                }
                if status.refused > 0 {
                    Text(status.refused == 1
                         ? "Google Health didn’t accept 1 entry. Edit it to try again."
                         : "Google Health didn’t accept \(status.refused) entries. Edit them to try again.")
                        .secondaryNote(.subheadline)
                }
            } else if saving.message != nil {
                Button("Try again") { Task { await saving.load(device) } }
            }
            if let message = saving.message {
                Text(message).foregroundStyle(Color.red.forText)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("Saves what you log here from now on. Turning it off keeps what’s already saved.")
                // Apple Health shows the reading switches off again, and never tells the app when they stay off.
                if device == .appleWatch { Text("When Apple Health asks, turn on reading too, or food imports stop.") }
            }
        }
        .task(id: device) { await saving.load(device) }
    }

    private func set(_ enabled: Bool) {
        Task {
            await saving.set(enabled, for: device)
            await onUpdate()
        }
    }
}
