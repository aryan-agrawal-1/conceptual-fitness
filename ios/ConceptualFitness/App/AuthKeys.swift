import CryptoKit
import Foundation
import LocalAuthentication
import Security

final class DeviceSigningKeyStore {
    private let tag = Data("com.conceptualfitness.device-signing-key.v1".utf8)

    func enrollmentAvailabilityError() -> SensitiveActionError? {
        guard Self.secureEnclaveAvailable else {
            return .secureEnclaveUnavailable
        }
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return .authenticationUnavailable
        }
        return nil
    }

    func publicKeyBase64() throws -> String {
        let key = try privateKey()
        guard let publicKey = SecKeyCopyPublicKey(key),
              let representation = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?,
              representation.count == 65,
              representation.first == 0x04
        else {
            throw SensitiveActionError.signingKeyUnavailable
        }
        return representation.base64EncodedString()
    }

    func replaceKeyAndGetPublicKeyBase64() throws -> String {
        deleteKey()
        return try publicKeyBase64()
    }

    func signatureBase64(for message: Data, reason: String) async throws -> String {
        guard Self.secureEnclaveAvailable else {
            throw SensitiveActionError.secureEnclaveUnavailable
        }
        let context = LAContext()
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            throw policyError ?? SensitiveActionError.authenticationUnavailable
        }
        try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        let key = try existingPrivateKey(authenticationContext: context)
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            key,
            .ecdsaSignatureMessageX962SHA256,
            message as CFData,
            &error
        ) as Data? else {
            throw Self.failure(error)
        }
        return signature.base64EncodedString()
    }

    func deleteKey() {
        SecItemDelete(keyQuery() as CFDictionary)
    }

    private func privateKey() throws -> SecKey {
        if let key = try? existingPrivateKey(authenticationContext: nil) {
            return key
        }
        guard Self.secureEnclaveAvailable else {
            throw SensitiveActionError.secureEnclaveUnavailable
        }
        var accessError: Unmanaged<CFError>?
        guard let accessControl = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            [.privateKeyUsage, .userPresence],
            &accessError
        ) else {
            throw Self.failure(accessError)
        }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: tag,
                kSecAttrAccessControl as String: accessControl,
            ],
        ]
        var keyError: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &keyError) else {
            throw Self.failure(keyError)
        }
        return key
    }

    private func existingPrivateKey(authenticationContext: LAContext?) throws -> SecKey {
        var query = keyQuery()
        query[kSecReturnRef as String] = true
        if let authenticationContext {
            query[kSecUseAuthenticationContext as String] = authenticationContext
        }
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let key = result as! SecKey?
        else {
            throw SensitiveActionError.signingKeyUnavailable
        }
        return key
    }

    private func keyQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassKey,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrApplicationTag as String: tag,
        ]
    }

    private static func failure(_ error: Unmanaged<CFError>?) -> Error {
        error?.takeRetainedValue() ?? SensitiveActionError.signingKeyUnavailable
    }

    private static var secureEnclaveAvailable: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        SecureEnclave.isAvailable
        #endif
    }
}

class KeychainStore {
    private let service: String
    private let refreshAccount = "refresh-token"
    private let deviceAccount = "device-id"
    private let cachedSessionAccount = "verified-session"
    private let appleUserAccount = "apple-user-id"
    #if DEBUG
    private let debugSeedAccount = "debug-seed-refresh-token"
    #endif

    init(service: String = "com.conceptualfitness.auth") {
        self.service = service
    }

    var appleUserID: String? {
        get { read(account: appleUserAccount) }
        set { replace(newValue, account: appleUserAccount) }
    }

    private struct CachedSession: Codable {
        let baseURL: String
        let session: AuthSession
    }

    func cacheSession(_ session: AuthSession, baseURL: URL) {
        guard let data = try? JSONEncoder().encode(CachedSession(baseURL: baseURL.absoluteString, session: session)),
              let value = String(data: data, encoding: .utf8) else { return }
        save(value, account: cachedSessionAccount)
    }

    func cachedSession(baseURL: URL) -> AuthSession? {
        guard let value = read(account: cachedSessionAccount),
              let cached = try? JSONDecoder().decode(CachedSession.self, from: Data(value.utf8)),
              cached.baseURL == baseURL.absoluteString else { return nil }
        return cached.session
    }

    var refreshToken: String? {
        get { read(account: refreshAccount) }
        set { replace(newValue, account: refreshAccount) }
    }

    private func replace(_ value: String?, account: String) {
        if let value {
            save(value, account: account)
        } else {
            delete(account: account)
        }
    }

    var deviceID: String {
        if let existing = read(account: deviceAccount) {
            return existing
        }
        let next = UUID().uuidString + "-" + UUID().uuidString
        save(next, account: deviceAccount)
        return next
    }

    #if DEBUG
    func debugSeed(refreshToken: String, deviceID: String) -> Bool {
        guard !refreshToken.isEmpty, !deviceID.isEmpty,
              read(account: debugSeedAccount) != refreshToken
        else { return false }
        clearTokens()
        save(refreshToken, account: debugSeedAccount)
        save(deviceID, account: deviceAccount)
        self.refreshToken = refreshToken
        return true
    }
    #endif

    func clearTokens() {
        delete(account: refreshAccount)
        delete(account: cachedSessionAccount)
        delete(account: appleUserAccount)
    }

    func read(account: String) -> String? {
        var query = itemQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    func save(_ value: String, account: String) {
        let data = Data(value.utf8)
        let query = itemQuery(account: account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        if SecItemUpdate(query as CFDictionary, attributes as CFDictionary) != errSecSuccess {
            var add = query
            add.merge(attributes) { _, new in new }
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    func delete(account: String) {
        SecItemDelete(itemQuery(account: account) as CFDictionary)
    }

    private func itemQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}
