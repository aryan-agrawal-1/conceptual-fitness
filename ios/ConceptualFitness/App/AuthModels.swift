import Foundation

enum AuthState: Equatable {
    case checking
    case signedOut
    case signingIn
    case authenticated(AuthSession)
    case deletionScheduled(Date, String?)
    case failed(String)
}

enum HealthConnectionState: String, Codable, Equatable {
    case connected
    case disconnected
    case errored
}

struct AuthSession: Codable, Equatable {
    let user: AuthUser
    let healthConnection: HealthConnectionStatus
    let profile: AuthProfileStatus

    enum CodingKeys: String, CodingKey {
        case user
        case healthConnection = "health_connection"
        case profile
    }
}

struct TokenResponse: Decodable {
    let accessToken: String
    let refreshToken: String
    let tokenType: String
    let expiresIn: Int

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
    }
}

struct EmptyResponse: Decodable {}

enum SignInProvider: String, Codable, Equatable {
    case apple
    case google
}

struct AuthUser: Codable, Equatable {
    let id: String
    var signInProvider: SignInProvider? = nil
    let email: String?
    let firstName: String?
    let lastName: String?

    enum CodingKeys: String, CodingKey {
        case id
        case signInProvider = "sign_in_provider"
        case email
        case firstName = "first_name"
        case lastName = "last_name"
    }
}

struct HealthConnectionStatus: Codable, Equatable {
    let provider: String?
    let status: HealthConnectionState
    let connectedAt: String?
    let lastSyncAt: String?
    let lastError: String?

    enum CodingKeys: String, CodingKey {
        case provider
        case status
        case connectedAt = "connected_at"
        case lastSyncAt = "last_sync_at"
        case lastError = "last_error"
    }
}

struct AuthProfileStatus: Codable, Equatable {
    let onboardingCompletedAt: String?
    let weatherEnabled: Bool

    enum CodingKeys: String, CodingKey {
        case onboardingCompletedAt = "onboarding_completed_at"
        case weatherEnabled = "weather_enabled"
    }
}

enum AuthError: Error {
    case badURL
    case badCallback
    case missingRefreshToken
}

enum SensitiveActionError: LocalizedError {
    case cancelled
    case secureEnclaveUnavailable
    case authenticationUnavailable
    case signingKeyUnavailable

    var errorDescription: String? {
        switch self {
        case .cancelled:
            nil
        case .secureEnclaveUnavailable:
            "Face ID or device passcode confirmation requires a physical device with Secure Enclave support."
        case .authenticationUnavailable:
            "Face ID or device passcode is unavailable. Check your device security settings and try again."
        case .signingKeyUnavailable:
            "This device’s protected signing key is unavailable. Sign in again to reconnect this device."
        }
    }
}

struct HTTPResponseError: Error {
    let statusCode: Int
    let code: String?
}

enum SensitiveActionPurpose: String {
    case export
    case deleteAccount = "delete_account"
    case recoverDeletion = "recover_deletion"
    case enrollDevice = "enroll_device"
}

struct SignInRefusal: Error {
    let reason: String
}

struct AppleNonceResponse: Decodable {
    let nonce: String
}

struct AppleCompletionResponse: Decodable {
    let status: String
    let code: String?
    let grant: String?
    let purpose: String?
}

struct StartURLResponse: Decodable {
    let authorizationURL: String

    enum CodingKeys: String, CodingKey {
        case authorizationURL = "authorization_url"
    }
}
