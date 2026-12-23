import UIKit

enum SignInServicesFailure: Int {
    case cancelled = 1
    case appleUnavailable

    private static let domain = "com.conceptualfitness.sign-in-services"

    var error: NSError { NSError(domain: Self.domain, code: rawValue) }

    init?(_ error: Error) {
        let error = error as NSError
        guard error.domain == Self.domain else { return nil }
        self.init(rawValue: error.code)
    }
}

extension Notification.Name {
    static let appleCredentialRevoked = Notification.Name("com.conceptualfitness.apple-credential-revoked")
}

@objc(AppleCredentialProviding)
protocol AppleCredentialProviding: NSObjectProtocol {
    var user: String { get }
    var identityToken: Data? { get }
    var authorizationCode: Data? { get }
    var givenName: String? { get }
    var familyName: String? { get }
}

@MainActor
@objc(SignInServicesProviding)
protocol SignInServicesProviding: NSObjectProtocol {
    func appleCredential(hashedNonce: String, requestsProfile: Bool) async throws -> AppleCredentialProviding
    func isAppleCredentialRevoked(user: String) async -> Bool
    func webCallback(from url: URL, scheme: String) async throws -> URL
    func appleButton(cornerRadius: CGFloat, action: @escaping () -> Void) -> UIView
}
