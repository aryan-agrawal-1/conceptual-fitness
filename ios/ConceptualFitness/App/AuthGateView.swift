import SwiftUI

struct AuthGateView: View {
    @ObservedObject var authStore: AuthStore
    @State private var isChoosingRestoreMethod = false

    var body: some View {
        #if DEBUG
        if LaunchArguments.contains("-FitnessTestSession"),
           let userID = ProcessInfo.processInfo.environment["FITNESS_TEST_USER_ID"] {
            AppShellView(authStore: authStore, session: .fitnessTest(userID: userID))
        } else if LaunchArguments.contains("-skipAuthForWeatherDebug") {
            AppShellView(authStore: authStore, session: .preview)
        } else {
            authContent
        }
        #else
        authContent
        #endif
    }

    private var authContent: some View {
        authStates
            .modifier(AppleHealthAccessModifier())
            .task { await authStore.bootstrap() }
            .onReceive(NotificationCenter.default.publisher(for: .appleCredentialRevoked)) { _ in
                Task { await authStore.handleAppleCredentialRevoked() }
            }
    }

    @ViewBuilder
    private var authStates: some View {
        switch authStore.state {
        case .checking:
            ProgressView()
        case .signedOut:
            signInView(errorMessage: nil)
        case .failed(let message):
            signInView(errorMessage: message)
        case .signingIn:
            ProgressView("Signing in")
        case .deletionScheduled(let deadline, let message):
            deletionScheduledView(deadline: deadline, message: message)
        case .authenticated(let session):
            if session.profile.onboardingCompletedAt != nil {
                AppShellView(authStore: authStore, session: session)
                    .id(session.user.id)
            } else {
                OnboardingView(authStore: authStore, session: session)
            }
        }
    }

    private func signInView(errorMessage: String?) -> some View {
        ZStack {
            OnboardingSky(scene: .welcome)
            GeometryReader { geometry in
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        Spacer(minLength: geometry.size.height * 0.42)
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Conceptual Fitness")
                                .font(.system(size: 40, weight: .bold, design: .rounded))
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityAddTraits(.isHeader)
                            Text("Sleep, recovery and training, turned into one clear daily picture.")
                                .font(.body.weight(.medium))
                                .foregroundStyle(.white.opacity(0.8))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .foregroundStyle(.white)

                        VStack(spacing: 12) {
                            if let errorMessage {
                                OnboardingErrorLabel(message: errorMessage)
                                    .accessibilityLabel("Sign-in error: \(errorMessage)")
                            }

                            AppleSignInButton {
                                Task { await authStore.signIn(with: .apple) }
                            }
                            .frame(height: SignInButtonMetrics.height)

                            Button {
                                Task { await authStore.signIn(with: .google) }
                            } label: {
                                Label("Continue with Google", systemImage: "person.crop.circle.badge.checkmark")
                                    .font(.system(size: SignInButtonMetrics.fontSize, weight: .medium))
                                    .frame(maxWidth: .infinity, minHeight: SignInButtonMetrics.height)
                            }
                            .signInCapsule()

                            Button("Restore an account scheduled for deletion") {
                                isChoosingRestoreMethod = true
                            }
                            .buttonStyle(OnboardingQuietButtonStyle())
                            .font(.subheadline)
                            .accessibilityHint("Signs in and restores the account if it is still within the 14-day recovery period")
                            .restoreMethodDialog(isPresented: $isChoosingRestoreMethod, authStore: authStore)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
                    .frame(minHeight: geometry.size.height)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func deletionScheduledView(deadline: Date, message: String?) -> some View {
        ZStack {
            AppBackground()

            VStack(alignment: .leading, spacing: 20) {
                Spacer()
                Image(systemName: deadline > Date() ? "clock.badge.exclamationmark" : "trash.slash")
                    .font(.system(size: 52, weight: .semibold))
                    .foregroundStyle(deadline > Date() ? .orange : .secondary)
                    .symbolRenderingMode(.hierarchical)

                Text("Account deletion scheduled")
                    .font(.title.bold())

                Text(deadline > Date()
                     ? "Your account is suspended and its app data is scheduled for permanent deletion on \(deadline.formatted(date: .long, time: .shortened))."
                     : "The scheduled deletion time has arrived. Ask the server to confirm whether restoration is still available.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let message {
                    Text(message)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.red)
                        .accessibilityLabel("Restoration error: \(message)")
                }

                Button {
                    if let provider = authStore.deletionSignInProvider {
                        Task { await authStore.restoreDeletedAccount(using: provider) }
                    } else {
                        isChoosingRestoreMethod = true
                    }
                } label: {
                    Label("Restore account", systemImage: "arrow.uturn.backward.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityHint("Sign in the same way as before to cancel the deletion")
                .restoreMethodDialog(isPresented: $isChoosingRestoreMethod, authStore: authStore)

                if deadline <= Date() {
                    Button("Return to sign in") {
                        authStore.continueAfterRecoveryPeriod()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .accessibilityHint("Returns to the sign-in screen to start a new account")
                }

                Spacer()
            }
            .padding(28)
        }
    }
}

private enum SignInButtonMetrics {
    static let height: CGFloat = 50
    static let fontSize: CGFloat = 19
}

private struct AppleSignInButton: View {
    let action: () -> Void
    @State private var services: SignInServicesProviding?

    var body: some View {
        ZStack {
            if let services {
                AppleSignInControl(services: services, action: action)
            } else {
                placeholder
            }
        }
        .task { services = await SignInServices.load().value }
    }

    private var placeholder: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "apple.logo")
                    .font(.system(size: 15))
                    .offset(y: -1)
                    .accessibilityHidden(true)
                Text("Continue with Apple")
                    .font(.system(size: SignInButtonMetrics.fontSize, weight: .medium))
            }
            .frame(maxWidth: .infinity, minHeight: SignInButtonMetrics.height)
        }
        .signInCapsule()
    }
}

private extension View {
    func signInCapsule() -> some View {
        buttonStyle(.plain)
            .foregroundStyle(.black)
            .background(.white, in: Capsule())
    }

    func restoreMethodDialog(isPresented: Binding<Bool>, authStore: AuthStore) -> some View {
        confirmationDialog(
            "How did you sign in to that account?",
            isPresented: isPresented,
            titleVisibility: .visible
        ) {
            Button("Restore with Apple") {
                Task { await authStore.restoreDeletedAccount(using: .apple) }
            }
            Button("Restore with Google") {
                Task { await authStore.restoreDeletedAccount(using: .google) }
            }
        }
    }
}

private struct AppleSignInControl: UIViewRepresentable {
    let services: SignInServicesProviding
    let action: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    func makeUIView(context: Context) -> UIView {
        let coordinator = context.coordinator
        return services.appleButton(cornerRadius: SignInButtonMetrics.height / 2) { coordinator.action() }
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.action = action
    }

    final class Coordinator {
        var action: () -> Void

        init(action: @escaping () -> Void) {
            self.action = action
        }
    }
}

#if DEBUG
private extension AuthSession {
    static func fitnessTest(userID: String) -> AuthSession {
        AuthSession(
            user: AuthUser(
                id: userID,
                email: "fitness-test@local.invalid",
                firstName: "Test",
                lastName: "User"
            ),
            healthConnection: HealthConnectionStatus(
                provider: "google_health",
                status: .connected,
                connectedAt: nil,
                lastSyncAt: nil,
                lastError: nil
            ),
            profile: AuthProfileStatus(
                onboardingCompletedAt: FitnessDate.string(Date().addingTimeInterval(-30 * 86400)),
                weatherEnabled: false
            )
        )
    }
}
#endif
