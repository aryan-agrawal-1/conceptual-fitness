import AuthenticationServices
import UIKit

@objc(SignInServicesProvider)
final class SignInServicesProvider: NSObject, SignInServicesProviding {
    private let appleAuthorization = AppleAuthorizationRequester()
    private var webSession: ASWebAuthenticationSession?

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            forName: ASAuthorizationAppleIDProvider.credentialRevokedNotification, object: nil, queue: .main
        ) { _ in
            NotificationCenter.default.post(name: .appleCredentialRevoked, object: nil)
        }
    }

    func appleCredential(hashedNonce: String, requestsProfile: Bool) async throws -> AppleCredentialProviding {
        do {
            return AppleCredential(try await appleAuthorization.credential(
                hashedNonce: hashedNonce, requestsProfile: requestsProfile
            ))
        } catch let error as ASAuthorizationError {
            throw (error.code == .canceled ? SignInServicesFailure.cancelled : .appleUnavailable).error
        }
    }

    func isAppleCredentialRevoked(user: String) async -> Bool {
        let state = try? await ASAuthorizationAppleIDProvider().credentialState(forUserID: user)
        return state == .revoked || state == .notFound
    }

    func webCallback(from url: URL, scheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { callbackURL, error in
                if let callbackURL {
                    continuation.resume(returning: callbackURL)
                } else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                    continuation.resume(throwing: SignInServicesFailure.cancelled.error)
                } else {
                    continuation.resume(throwing: error ?? URLError(.badServerResponse))
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            webSession = session
            session.start()
        }
    }

    func appleButton(cornerRadius: CGFloat, action: @escaping () -> Void) -> UIView {
        let button = ASAuthorizationAppleIDButton(authorizationButtonType: .continue, authorizationButtonStyle: .white)
        button.cornerRadius = cornerRadius
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return button
    }
}

extension SignInServicesProvider: ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        .signIn
    }
}

private extension ASPresentationAnchor {
    static var signIn: ASPresentationAnchor {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow } ?? ASPresentationAnchor()
    }
}

private final class AppleCredential: NSObject, AppleCredentialProviding {
    let user: String
    let identityToken: Data?
    let authorizationCode: Data?
    let givenName: String?
    let familyName: String?

    init(_ credential: ASAuthorizationAppleIDCredential) {
        user = credential.user
        identityToken = credential.identityToken
        authorizationCode = credential.authorizationCode
        givenName = credential.fullName?.givenName
        familyName = credential.fullName?.familyName
    }
}

@MainActor
final class AppleAuthorizationRequester: NSObject, ASAuthorizationControllerDelegate,
    ASAuthorizationControllerPresentationContextProviding {
    private var continuation: CheckedContinuation<ASAuthorizationAppleIDCredential, Error>?
    private var controller: ASAuthorizationController?

    func credential(hashedNonce: String, requestsProfile: Bool) async throws -> ASAuthorizationAppleIDCredential {
        let request = ASAuthorizationAppleIDProvider().createRequest()
        request.requestedScopes = requestsProfile ? [.fullName, .email] : []
        request.nonce = hashedNonce
        let controller = ASAuthorizationController(authorizationRequests: [request])
        controller.delegate = self
        controller.presentationContextProvider = self
        self.controller = controller
        finish(.failure(CancellationError()))
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            controller.performRequests()
        }
    }

    nonisolated func authorizationController(
        controller: ASAuthorizationController,
        didCompleteWithAuthorization authorization: ASAuthorization
    ) {
        let credential = authorization.credential as? ASAuthorizationAppleIDCredential
        MainActor.assumeIsolated {
            if let credential {
                finish(.success(credential))
            } else {
                finish(.failure(URLError(.badServerResponse)))
            }
        }
    }

    nonisolated func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        MainActor.assumeIsolated { finish(.failure(error)) }
    }

    nonisolated func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        MainActor.assumeIsolated { .signIn }
    }

    private func finish(_ result: Result<ASAuthorizationAppleIDCredential, Error>) {
        continuation?.resume(with: result)
        continuation = nil
        controller = nil
    }
}
