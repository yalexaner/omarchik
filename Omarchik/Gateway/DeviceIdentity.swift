import CryptoKit
import Foundation
import Security

protocol CredentialStore: Sendable {
    func prepareInstall() throws
    func read(_ account: String) throws -> Data?
    func save(_ data: Data, account: String) throws
    func remove(_ account: String) throws
}

struct KeychainCredentials: CredentialStore {
    private let service = "dev.yachmenev.omarchik.gateway"
    private let installKey = "gateway.install.initialized"

    func prepareInstall() throws {
        guard !UserDefaults.standard.bool(forKey: installKey) else { return }
        let status = SecItemDelete(base as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GatewayError.credentialsUnavailable
        }
        UserDefaults.standard.set(true, forKey: installKey)
    }

    func read(_ account: String) throws -> Data? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw GatewayError.credentialsUnavailable }
        return data
    }

    func save(_ data: Data, account: String) throws {
        let request = query(account)
        let values = [kSecValueData as String: data]
        let updated = SecItemUpdate(request as CFDictionary, values as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw GatewayError.credentialsUnavailable }
        var new = request.merging(values) { current, _ in current }
        new[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(new as CFDictionary, nil) == errSecSuccess else {
            throw GatewayError.credentialsUnavailable
        }
    }

    func remove(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GatewayError.credentialsUnavailable
        }
    }

    private var base: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
    }

    private func query(_ account: String) -> [String: Any] {
        var query = base
        query[kSecAttrAccount as String] = account
        return query
    }
}

enum DeviceIdentity {
    static func privateKey(in store: any CredentialStore) throws -> Curve25519.Signing.PrivateKey {
        if let bytes = try store.read("identity") {
            guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: bytes) else {
                throw GatewayError.credentialsUnavailable
            }
            return key
        }
        let key = Curve25519.Signing.PrivateKey()
        try store.save(key.rawRepresentation, account: "identity")
        return key
    }

    static func tokenAccount(origin: String) -> String { "token:" + origin }
    static func pendingReplacementAccount(origin: String) -> String { "pending-replacement:" + origin }

    static func connect(
        challenge: ConnectChallenge, token: AuthToken, key: Curve25519.Signing.PrivateKey, version: String
    ) throws -> ConnectParameters {
        let publicKey = key.publicKey.rawRepresentation
        let client = ConnectParameters.Client(version: version)
        let deviceID = SHA256.hash(data: publicKey).map { String(format: "%02x", $0) }.joined()
        let scopes = ["operator.read", "operator.write", "operator.admin"]
        let role = "operator"
        let signed = signingPayload(
            deviceID: deviceID, client: client, scopes: scopes, challenge: challenge, token: token.value
        )
        let signature = try key.signature(for: Data(signed.utf8))
        return ConnectParameters(
            client: client, role: role, scopes: scopes,
            device: .init(
                id: deviceID, publicKey: base64URL(publicKey), signature: base64URL(signature),
                signedAt: challenge.timestamp, nonce: challenge.nonce
            ),
            auth: token
        )
    }

    static func signingPayload(
        deviceID: String, client: ConnectParameters.Client,
        scopes: [String], challenge: ConnectChallenge, token: String
    ) -> String {
        [
            "v3", deviceID, client.id, client.mode, "operator", scopes.joined(separator: ","),
            String(challenge.timestamp),
            token, challenge.nonce, client.platform, ""
        ].joined(separator: "|")
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

enum AuthCredentialKind: Equatable, Sendable {
    case bootstrap
    case device
}

enum AuthToken: Encodable, Sendable {
    case bootstrap(String)
    case device(String)

    var kind: AuthCredentialKind {
        switch self {
        case .bootstrap: .bootstrap
        case .device: .device
        }
    }

    var value: String {
        switch self {
        case .bootstrap(let token), .device(let token): token
        }
    }

    private enum CodingKeys: String, CodingKey { case token, deviceToken }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .bootstrap(let token): try values.encode(token, forKey: .token)
        case .device(let token): try values.encode(token, forKey: .deviceToken)
        }
    }
}

struct ConnectParameters: Encodable {
    struct Client: Encodable {
        let id = "openclaw-ios"
        let mode = "ui"
        let platform = "ios"
        let version: String
    }

    struct Device: Encodable {
        let id: String
        let publicKey: String
        let signature: String
        let signedAt: Int64
        let nonce: String
    }

    let minProtocol = AppMetadata.gatewayProtocolVersion
    let maxProtocol = AppMetadata.gatewayProtocolVersion
    let client: Client
    let role: String
    let scopes: [String]
    let device: Device
    let auth: AuthToken
}
