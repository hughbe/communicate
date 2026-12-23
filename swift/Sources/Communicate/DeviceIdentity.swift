import CryptoKit
import Foundation
import Security

/// The secret key that proves who a device is.
///
/// Each side of a ``Connection`` proves that it holds the key for its ``publicIdentity``. To
/// recognize a device later, save its public identity after checking who it belongs to. Pairing
/// with a ``PairingHost`` does both.
///
/// Use the same identity each time the app runs. ``stored(in:whileLocked:)`` creates one the first time and
/// keeps it in the keychain. An identity made with ``init()`` lasts only as long as you keep it.
public struct DeviceIdentity: Sendable {
    let key: P256.KeyAgreement.PrivateKey

    /// Creates a new random identity.
    public init() {
        key = P256.KeyAgreement.PrivateKey()
    }

    /// Creates an identity from the bytes of ``secretRepresentation``.
    public init(secretRepresentation: Data) throws {
        key = try P256.KeyAgreement.PrivateKey(x963Representation: secretRepresentation)
    }

    /// The secret key in X9.63 form, which is 97 bytes. Anyone who has it can pretend to be this
    /// device, so keep it somewhere safe.
    public var secretRepresentation: Data {
        key.x963Representation
    }

    /// The half of the identity that other devices see. It isn't secret.
    public var publicIdentity: PublicIdentity {
        PublicIdentity(key: key.publicKey)
    }

    /// The identity saved in the keychain under `service`. The first call creates it.
    ///
    /// The identity doesn't move to other devices with a backup. By default it can be read only while the
    /// device is unlocked.
    ///
    /// - Parameters:
    ///   - service: A name for the identity, such as the app's bundle ID.
    ///   - whileLocked: Whether the identity must also be readable while the device is locked, once the
    ///     user has unlocked it after it started. Pass `true` if the app connects in the background. This
    ///     also changes an identity that is already saved, and it stays that way. It has no effect on a
    ///     Mac, where the keychain stays open while the screen is locked.
    /// - Throws: ``KeychainError`` if the keychain can't be used.
    public static func stored(in service: String, whileLocked: Bool = false) throws -> DeviceIdentity {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "Device identity",
        ]
        func load() throws -> DeviceIdentity? {
            var result: AnyObject?
            let status = SecItemCopyMatching(query.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &result)
            switch status {
            case errSecSuccess: return try DeviceIdentity(secretRepresentation: result as? Data ?? Data())
            case errSecItemNotFound: return nil
            default: throw KeychainError(status: status)
            }
        }
        if let saved = try load() {
            #if !os(macOS)
            if whileLocked {
                let change = [kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
                let status = SecItemUpdate(query as CFDictionary, change as CFDictionary)
                guard status == errSecSuccess else { throw KeychainError(status: status) }
            }
            #endif
            return saved
        }

        let identity = DeviceIdentity()
        let status = SecItemAdd(query.merging([
            kSecValueData as String: identity.secretRepresentation,
            kSecAttrAccessible as String: whileLocked
                ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]) { $1 } as CFDictionary, nil)
        // Another part of the app may have created it since the first look.
        if status == errSecDuplicateItem, let saved = try load() { return saved }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return identity
    }
}

/// A device's public key, which stays the same for as long as the device keeps its
/// ``DeviceIdentity``.
///
/// Two connections with equal public identities reached the same device. The identity alone
/// doesn't say whose device that is. Pair with the device to find out, and keep it in
/// ``TrustedDevices`` to recognize it later.
public struct PublicIdentity: Sendable, Hashable, Codable, CustomStringConvertible {
    /// The public key in X9.63 form, which is 65 bytes.
    public let rawRepresentation: Data

    init(key: P256.KeyAgreement.PublicKey) {
        rawRepresentation = key.x963Representation
    }

    /// Creates a public identity from the bytes of ``rawRepresentation``.
    public init(rawRepresentation: Data) throws {
        self.init(key: try P256.KeyAgreement.PublicKey(x963Representation: rawRepresentation))
    }

    public init(from decoder: any Decoder) throws {
        try self.init(rawRepresentation: decoder.singleValueContainer().decode(Data.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawRepresentation)
    }

    /// The first eight bytes of the key's SHA-256 hash in hexadecimal, for logs. It is too short
    /// for deciding whether to trust a device.
    public var description: String {
        SHA256.hash(data: rawRepresentation).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// The keychain refused to read or save a ``DeviceIdentity``.
public struct KeychainError: Error, Sendable, Equatable, LocalizedError {
    /// The Security framework's result code.
    public var status: OSStatus

    public var errorDescription: String? {
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
        return "The keychain couldn’t be used: \(reason)"
    }
}
