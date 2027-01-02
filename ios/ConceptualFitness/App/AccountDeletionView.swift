import OSLog
import SwiftUI

struct AccountDeletionView: View {
    @ObservedObject var authStore: AuthStore
    let userID: String

    @State private var confirmation = ""
    @State private var isScheduling = false
    @State private var showFinalConfirmation = false
    @State private var errorMessage: String?

    private let logger = Logger(subsystem: "ConceptualFitness", category: "AccountDeletion")
    fileprivate static let failureMessage = "Account deletion couldn’t be scheduled. Check your connection and try again."

    init(
        authStore: AuthStore, userID: String,
        confirmation: String = "", isScheduling: Bool = false, errorMessage: String? = nil
    ) {
        self.authStore = authStore
        self.userID = userID
        _confirmation = State(initialValue: confirmation)
        _isScheduling = State(initialValue: isScheduling)
        _errorMessage = State(initialValue: errorMessage)
    }

    var body: some View {
        Form {
            Section {
                Text("All data in your account is permanently erased after 14 days. Until then, you can restore it by signing in the same way.")
                Text("Data in Apple Health or your Google account isn’t touched.")
                    .secondaryNote()
            }

            Section {
                TextField("Type DELETE", text: $confirmation)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .accessibilityLabel("Deletion confirmation")
                    .accessibilityHint("Enter the word DELETE in capital letters")

                if isScheduling {
                    HStack {
                        ProgressView()
                        Text("Confirming…")
                    }
                    .accessibilityElement(children: .combine)
                } else {
                    Button("Schedule account deletion", role: .destructive) {
                        showFinalConfirmation = true
                    }
                    .disabled(confirmation != "DELETE")
                    .accessibilityHint("Opens the final account deletion confirmation")
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .foregroundStyle(Color.red.forText)
                        .accessibilityLabel("Deletion error: \(errorMessage)")
                    Button("Try again") { showFinalConfirmation = true }
                        .disabled(confirmation != "DELETE" || isScheduling)
                }
            }
        }
        .navigationTitle("Delete account")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "Schedule permanent deletion?",
            isPresented: $showFinalConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete account in 14 days", role: .destructive) {
                Task { await scheduleDeletion() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You’ll be signed out everywhere now. You can restore the account for 14 days.")
        }
    }

    @MainActor
    private func scheduleDeletion() async {
        guard confirmation == "DELETE", !isScheduling else { return }
        isScheduling = true
        errorMessage = nil
        defer { isScheduling = false }

        do {
            let grant = try await authStore.sensitiveActionGrant(for: .deleteAccount)
            let response: DeletionStatusResponse = try await authStore.authenticatedJSON(
                path: "/account/deletion",
                method: "POST",
                body: [
                    "confirmation": confirmation,
                    "sensitive_action_grant": grant,
                    "device_id": authStore.sensitiveActionDeviceID,
                ]
            )
            guard let scheduledFor = DashboardFormatters.parseBackendDateTime(response.scheduledFor) else {
                throw URLError(.cannotParseResponse)
            }
            authStore.completeDeletionScheduling(userID: userID, scheduledFor: scheduledFor)
        } catch {
            guard let message = AuthStore.sensitiveActionMessage(
                for: error,
                fallback: Self.failureMessage
            ) else { return }
            logger.error("Account deletion scheduling failed: \(String(describing: type(of: error)), privacy: .public)")
            errorMessage = message
        }
    }
}

private struct DeletionStatusResponse: Decodable {
    let scheduledFor: String?

    enum CodingKeys: String, CodingKey {
        case scheduledFor = "scheduled_for"
    }
}

#if DEBUG
enum AccountDeletionPreviewState: String {
    case idle, loading, error, hardwareUnavailable, scheduled, expired

    static var current: Self? {
        LaunchArguments.value(after: "-AccountDeletionPreview").flatMap(Self.init)
    }

    @MainActor @ViewBuilder var view: some View {
        switch self {
        case .scheduled: AuthGateView(authStore: .deletionPreview(deadline: Date().addingTimeInterval(7 * 24 * 60 * 60)))
        case .expired: AuthGateView(authStore: .deletionPreview(deadline: Date().addingTimeInterval(-60)))
        case .idle, .loading, .error, .hardwareUnavailable:
            NavigationStack {
                AccountDeletionView(
                    authStore: AuthStore(),
                    userID: "preview",
                    confirmation: self == .idle ? "" : "DELETE",
                    isScheduling: self == .loading,
                    errorMessage: errorMessage
                )
            }
        }
    }

    @MainActor private var errorMessage: String? {
        switch self {
        case .error: AccountDeletionView.failureMessage
        case .hardwareUnavailable: SensitiveActionError.secureEnclaveUnavailable.errorDescription
        default: nil
        }
    }
}
#endif

#Preview {
    NavigationStack {
        AccountDeletionView(authStore: AuthStore(), userID: "preview")
    }
}
