import CryptoKit
import Foundation

/// The key agreement that a ``NoiseHandshake`` uses.
///
/// Connections use ``NoiseP256``. The published test vectors for the Noise framework use
/// Curve25519, so the tests run the same handshake code with that curve.
protocol NoiseCurve {
    associatedtype PrivateKey: Sendable
    associatedtype PublicKey: Sendable
    static var name: String { get }
    static var publicKeyLength: Int { get }
    static func makePrivateKey() -> PrivateKey
    static func publicKey(of key: PrivateKey) -> PublicKey
    static func encode(_ key: PublicKey) -> Data
    static func decode(_ data: Data) throws -> PublicKey
    static func sharedSecret(_ key: PrivateKey, _ other: PublicKey) throws -> SharedSecret
}

enum NoiseP256: NoiseCurve {
    static let name = "P256"
    static let publicKeyLength = 65
    static func makePrivateKey() -> P256.KeyAgreement.PrivateKey { .init() }
    static func publicKey(of key: P256.KeyAgreement.PrivateKey) -> P256.KeyAgreement.PublicKey { key.publicKey }
    static func encode(_ key: P256.KeyAgreement.PublicKey) -> Data { key.x963Representation }
    static func decode(_ data: Data) throws -> P256.KeyAgreement.PublicKey { try .init(x963Representation: data) }
    static func sharedSecret(_ key: P256.KeyAgreement.PrivateKey, _ other: P256.KeyAgreement.PublicKey) throws -> SharedSecret {
        try key.sharedSecretFromKeyAgreement(with: other)
    }
}

/// The part of a ``NoiseHandshake`` that stays safe if someone builds a quantum computer that can
/// break elliptic curves.
///
/// The side that connected sends a new ML-KEM-768 public key. The other side uses it to encrypt a
/// random secret, which both mix into the keys. An attacker who recorded the connection would have
/// to break both ML-KEM and the elliptic curve to read it.
struct NoiseKEM: Sendable {
    static let name = "MLKEM768"
    static let publicKeyLength = 1184
    static let ciphertextLength = 1088

    var makePrivateKey: @Sendable () throws -> MLKEM768.PrivateKey = { try .init() }
    var encapsulate: @Sendable (MLKEM768.PublicKey) throws -> KEM.EncapsulationResult = { try $0.encapsulate() }
}

/// Encrypts or decrypts a sequence of values with AES-256-GCM, counting a nonce up from 0 so
/// that no nonce is used twice and values can't be repeated, dropped or reordered.
struct NoiseCipher: Sendable {
    static let tagLength = 16

    let key: SymmetricKey
    private(set) var count: UInt64 = 0

    init(key: SymmetricKey) {
        self.key = key
    }

    private mutating func nextNonce() throws -> AES.GCM.Nonce {
        // The framework reserves the last nonce.
        guard count < .max else { throw ProtocolError.decryptionFailed }
        defer { count += 1 }
        return try AES.GCM.Nonce(data: Data(count: 4) + withUnsafeBytes(of: count.bigEndian) { Data($0) })
    }

    /// The ciphertext followed by its 16-byte tag.
    mutating func seal(_ plaintext: Data, authenticating additional: Data = Data()) throws -> Data {
        let box = try AES.GCM.seal(plaintext, using: key, nonce: nextNonce(), authenticating: additional)
        // CryptoKit returns slices of a larger buffer. Copy them into a value that starts at 0.
        return Data() + box.ciphertext + box.tag
    }

    mutating func open(_ sealed: Data, authenticating additional: Data = Data()) throws(ProtocolError) -> Data {
        guard sealed.count >= Self.tagLength else { throw .decryptionFailed }
        do {
            let box = try AES.GCM.SealedBox(
                nonce: nextNonce(),
                ciphertext: sealed.dropLast(Self.tagLength),
                tag: sealed.suffix(Self.tagLength)
            )
            return try AES.GCM.open(box, using: key, authenticating: additional)
        } catch {
            throw .decryptionFailed
        }
    }
}

/// The XX handshake of the [Noise Protocol Framework](https://noiseprotocol.org/noise.html),
/// revision 34, with AES-GCM and SHA-256.
///
/// Connections add ML-KEM as the framework's
/// [hybrid forward secrecy](https://github.com/noiseprotocol/noise_hfs_spec) extension describes,
/// which makes the handshake `Noise_XXhfs_P256+MLKEM768_AESGCM_SHA256`. The tests also run it
/// without, because the published test vectors don't have it.
///
/// The side that connected writes the first and third messages and the side that listened writes
/// the second. Afterwards both sides share keys that nobody else has, and each knows that the
/// other holds the secret key for ``remoteIdentity``.
struct NoiseHandshake<Curve: NoiseCurve> {
    enum Role: Sendable {
        /// The side that opened the connection.
        case initiator
        /// The side that accepted it.
        case responder
    }

    /// What a finished handshake produces.
    struct Result {
        var sending: NoiseCipher
        var receiving: NoiseCipher
        /// The hash of the whole handshake. Both sides have the same value, and it is different
        /// for every connection.
        var binding: Data
    }

    private let role: Role
    private let identity: Curve.PrivateKey
    private let ephemeral: Curve.PrivateKey
    private let kem: NoiseKEM?
    /// The initiator's ML-KEM key, until the responder has answered.
    private var kemKey: MLKEM768.PrivateKey?
    private var remoteKEMKey: MLKEM768.PublicKey?
    private var remoteEphemeral: Curve.PublicKey?
    /// The other side's public identity, once its message has been read.
    private(set) var remoteIdentity: Curve.PublicKey?

    private var hash: Data
    private var chainingKey: SymmetricKey
    private var cipher: NoiseCipher?

    init(
        role: Role,
        identity: Curve.PrivateKey,
        prologue: Data,
        ephemeral: Curve.PrivateKey = Curve.makePrivateKey(),
        kem: NoiseKEM? = NoiseKEM()
    ) {
        self.role = role
        self.identity = identity
        self.ephemeral = ephemeral
        self.kem = kem
        let pattern = kem == nil ? "XX_\(Curve.name)" : "XXhfs_\(Curve.name)+\(NoiseKEM.name)"
        let name = Data("Noise_\(pattern)_AESGCM_SHA256".utf8)
        hash = name.count <= 32 ? name + Data(count: 32 - name.count) : Data(SHA256.hash(data: name))
        chainingKey = SymmetricKey(data: hash)
        mixHash(prologue)
    }

    // MARK: Messages

    /// `-> e, e1`
    mutating func writeFirst(payload: Data = Data()) throws -> Data {
        var message = writeEphemeral()
        if let kem {
            let key = try kem.makePrivateKey()
            kemKey = key
            message += try encryptAndHash(key.publicKey.rawRepresentation)
        }
        return try message + encryptAndHash(payload)
    }

    mutating func readFirst(_ message: Data) throws(ProtocolError) -> Data {
        var message = message
        try readEphemeral(from: &message)
        if kem != nil {
            let key = try decryptAndHash(take(NoiseKEM.publicKeyLength, from: &message))
            do { remoteKEMKey = try MLKEM768.PublicKey(rawRepresentation: key) } catch { throw .malformedFrame }
        }
        return try decryptAndHash(message)
    }

    /// `<- e, ee, ekem1, s, es`
    mutating func writeSecond(payload: Data) throws -> Data {
        var message = writeEphemeral()
        try mixKey(ephemeral, remoteEphemeral)
        if let kem {
            // Some invalid keys are only noticed when they are used.
            guard let remoteKEMKey, let result = try? kem.encapsulate(remoteKEMKey) else { throw ProtocolError.malformedFrame }
            message += try encryptAndHash(result.encapsulated)
            mixKey(result.sharedSecret.withUnsafeBytes { Data($0) })
        }
        message += try encryptAndHash(Curve.encode(Curve.publicKey(of: identity)))
        try mixKey(identity, remoteEphemeral)
        return try message + encryptAndHash(payload)
    }

    mutating func readSecond(_ message: Data) throws(ProtocolError) -> Data {
        var message = message
        try readEphemeral(from: &message)
        try mixKey(ephemeral, remoteEphemeral)
        if kem != nil {
            let ciphertext = try decryptAndHash(take(NoiseKEM.ciphertextLength + NoiseCipher.tagLength, from: &message))
            guard let secret = try? kemKey?.decapsulate(ciphertext) else { throw .malformedFrame }
            kemKey = nil
            mixKey(secret.withUnsafeBytes { Data($0) })
        }
        try readIdentity(from: &message)
        try mixKey(ephemeral, remoteIdentity)
        return try decryptAndHash(message)
    }

    /// `-> s, se`
    mutating func writeThird(payload: Data) throws -> Data {
        let message = try encryptAndHash(Curve.encode(Curve.publicKey(of: identity)))
        try mixKey(identity, remoteEphemeral)
        return try message + encryptAndHash(payload)
    }

    mutating func readThird(_ message: Data) throws(ProtocolError) -> Data {
        var message = message
        try readIdentity(from: &message)
        try mixKey(ephemeral, remoteIdentity)
        return try decryptAndHash(message)
    }

    /// The keys for the records that follow the third message.
    func finish() -> Result {
        let (first, second) = expand(Data())
        return Result(
            sending: NoiseCipher(key: role == .initiator ? first : second),
            receiving: NoiseCipher(key: role == .initiator ? second : first),
            binding: hash
        )
    }

    // MARK: State

    private mutating func writeEphemeral() -> Data {
        let key = Curve.encode(Curve.publicKey(of: ephemeral))
        mixHash(key)
        return key
    }

    private mutating func readEphemeral(from message: inout Data) throws(ProtocolError) {
        let key = try take(Curve.publicKeyLength, from: &message)
        remoteEphemeral = try decode(key)
        mixHash(key)
    }

    private mutating func readIdentity(from message: inout Data) throws(ProtocolError) {
        remoteIdentity = try decode(decryptAndHash(take(Curve.publicKeyLength + NoiseCipher.tagLength, from: &message)))
    }

    private func take(_ count: Int, from message: inout Data) throws(ProtocolError) -> Data {
        guard message.count >= count else { throw .malformedFrame }
        defer { message = Data(message.dropFirst(count)) }
        return Data(message.prefix(count))
    }

    private func decode(_ key: Data) throws(ProtocolError) -> Curve.PublicKey {
        do { return try Curve.decode(key) } catch { throw .malformedFrame }
    }

    private mutating func mixHash(_ data: Data) {
        hash = Data(SHA256.hash(data: hash + data))
    }

    private mutating func mixKey(_ key: Curve.PrivateKey, _ other: Curve.PublicKey?) throws(ProtocolError) {
        guard let other, let secret = try? Curve.sharedSecret(key, other) else { throw .malformedFrame }
        mixKey(secret.withUnsafeBytes { Data($0) })
    }

    private mutating func mixKey(_ secret: Data) {
        let (chainingKey, key) = expand(secret)
        self.chainingKey = chainingKey
        cipher = NoiseCipher(key: key)
    }

    /// The framework's HKDF with two outputs.
    private func expand(_ secret: Data) -> (SymmetricKey, SymmetricKey) {
        let temporary = SymmetricKey(data: HMAC<SHA256>.authenticationCode(for: secret, using: chainingKey))
        let first = Data(HMAC<SHA256>.authenticationCode(for: Data([1]), using: temporary))
        let second = HMAC<SHA256>.authenticationCode(for: first + [2], using: temporary)
        return (SymmetricKey(data: first), SymmetricKey(data: second))
    }

    private mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
        let sealed = try cipher?.seal(plaintext, authenticating: hash) ?? plaintext
        mixHash(sealed)
        return sealed
    }

    private mutating func decryptAndHash(_ sealed: Data) throws(ProtocolError) -> Data {
        let plaintext = if cipher != nil { try cipher!.open(sealed, authenticating: hash) } else { sealed }
        mixHash(sealed)
        return plaintext
    }
}
