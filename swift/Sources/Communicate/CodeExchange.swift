import CryptoKit
import Foundation

/// Checks that the person using both devices typed the code from one into the other, without
/// revealing the code.
///
/// Most apps should use ``PairingHost`` and ``Connection/pair(using:code:)``, which do everything
/// described here. Use a `CodeExchange` only if your app needs to pair in another way.
///
/// A ``Connection`` is always encrypted, but the first time two devices meet, neither knows
/// whether it reached the right one. Another device could be in between, connected to both. To
/// rule that out, show a short random code on one device and ask the user to type it on the
/// other. Then each side makes a `CodeExchange` and they swap four values in messages:
///
/// 1. The side where the code was typed sends its ``share``.
/// 2. The side that shows the code sends its ``share``.
/// 3. The typing side calls ``proof(for:)`` with the other share and sends ``Proof/value``.
/// 4. The showing side checks that value with ``Proof/matches(_:)``. Only if it matches does it
///    send its own ``Proof/value``, which the typing side checks in the same way.
///
/// If both checks succeed, each side can save the other's ``PublicIdentity`` and doesn't need a
/// code next time.
///
/// ```swift
/// // On the device where the user typed the code:
/// let exchange = try await connection.codeExchange(code: typed, role: .typesCode)
/// ```
///
/// An attacker learns nothing from watching, and can test only one guess in each exchange. So
/// use a new exchange for every try, allow only a few tries for a code, and limit how many codes
/// can be tried in total. The order of the steps matters: the showing side must not send its
/// proof first, because that would let an attacker test a guess without being counted.
///
/// This is CPace, a password-authenticated key exchange, on the P-256 curve. <doc:Protocol>
/// describes the calculation.
public struct CodeExchange: Sendable {
    /// Which side of the exchange a device is on.
    public enum Role: Sendable {
        /// The user typed the code on this device.
        case typesCode
        /// This device shows the code.
        case showsCode
    }

    /// One side's evidence that it knows the code.
    public struct Proof: Sendable {
        /// The value to send to the other side.
        public let value: Data
        private let key: SymmetricKey
        private let role: Role

        fileprivate init(key: SymmetricKey, role: Role) {
            self.key = key
            self.role = role
            value = Data(HMAC<SHA256>.authenticationCode(for: Self.label(role), using: key))
        }

        /// Whether `value` proves that the other side knows the same code and is at the other end
        /// of the same connection.
        public func matches(_ value: Data) -> Bool {
            let other = Self.label(role == .typesCode ? .showsCode : .typesCode)
            return HMAC<SHA256>.isValidAuthenticationCode(value, authenticating: other, using: key)
        }

        private static func label(_ role: Role) -> Data {
            Data((role == .typesCode ? "entering" : "showing").utf8)
        }
    }

    /// The value to send to the other side first. It says nothing about the code.
    public let share: Data

    private let role: Role
    private let binding: Data
    private let secret: P256.KeyAgreement.PrivateKey

    /// Creates an exchange for the connection whose handshake hash is `binding`.
    init(code: String, role: Role, binding: Data, secret: P256.KeyAgreement.PrivateKey = .init()) throws {
        self.role = role
        self.binding = binding
        self.secret = secret
        share = Self.multiply(try Self.generator(code: code, binding: binding), by: secret)
    }

    /// Combines the other side's ``share`` with this one.
    ///
    /// - Throws: ``CodeExchangeError/invalidShare`` if the value is not a share.
    public func proof(for otherShare: Data) throws(CodeExchangeError) -> Proof {
        guard otherShare.count == 32, let point = Self.point(x: otherShare) else { throw .invalidShare }
        let shares = role == .typesCode ? share + otherShare : otherShare + share
        let input = Data("communicate code key\0".utf8) + Self.multiply(point, by: secret) + shares
        let key = HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: binding))
        return Proof(key: SymmetricKey(data: key), role: role)
    }

    /// A point on the curve that depends on the code and the connection.
    static func generator(code: String, binding: Data) throws(CodeExchangeError) -> P256.KeyAgreement.PublicKey {
        let input = Data("communicate code generator\0".utf8) + Data(code.utf8)
        let seed = SymmetricKey(data: HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: binding)))
        var generator: P256.KeyAgreement.PublicKey?
        for counter in UInt8.min ... .max {
            let candidate = point(x: Data(HMAC<SHA256>.authenticationCode(for: Data([counter]), using: seed)))
            generator = generator ?? candidate
            // About half of all values are on the curve. Always trying 32 keeps the time from
            // depending on the code.
            if counter >= 31, let generator { return generator }
        }
        throw .invalidShare
    }

    /// The point with this x-coordinate and an even y-coordinate, if the curve has one.
    private static func point(x: Data) -> P256.KeyAgreement.PublicKey? {
        try? P256.KeyAgreement.PublicKey(compressedRepresentation: Data([2]) + x)
    }

    /// The x-coordinate of `point` multiplied by `secret`.
    private static func multiply(_ point: P256.KeyAgreement.PublicKey, by secret: P256.KeyAgreement.PrivateKey) -> Data {
        // Key agreement on P-256 fails only for the point at infinity, which `point` can't be.
        try! secret.sharedSecretFromKeyAgreement(with: point).withUnsafeBytes { Data($0) }
    }
}

/// A ``CodeExchange`` could not be completed.
public enum CodeExchangeError: Error, Sendable, Equatable, LocalizedError {
    /// The value from the other side is not a ``CodeExchange/share``.
    case invalidShare

    public var errorDescription: String? {
        switch self {
        case .invalidShare: "The other device sent a value that isn’t part of a code exchange."
        }
    }
}
