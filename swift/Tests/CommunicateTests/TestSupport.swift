import CryptoKit
import Foundation
import Network
import Synchronization
@testable import Communicate

/// Encodes one TLV frame the way the Communicate protocol lays it out: a one-byte type, a
/// four-byte big-endian length, then the value.
func rawFrame(_ type: Int, _ value: Data) -> Data {
    var data = Data([UInt8(type)])
    withUnsafeBytes(of: UInt32(value.count).bigEndian) { data.append(contentsOf: $0) }
    return data + value
}

/// A plain TCP listener on a free localhost port that hands each connection's raw channel to
/// `handler`. Returns the port once the listener is ready.
func startRawServer(
    in group: inout ThrowingTaskGroup<Void, any Error>,
    isolation: isolated (any Actor)? = #isolation,
    handler: @escaping @Sendable (Channel) async throws -> Void
) async throws -> UInt16 {
    let (ports, continuation) = AsyncStream.makeStream(of: UInt16.self)
    group.addTask {
        defer { continuation.finish() }
        try await listen(onStateChange: { state, port in
            if state == .ready, let port { continuation.yield(port.rawValue) }
        }, handler: handler)
    }
    for await port in ports { return port }
    throw CancellationError()
}

/// A communicator listening on a free port without Bonjour, through the same
/// ``Communicator/host(advertise:txtRecord:port:onStateChange:onConnectionError:handler:)`` code apps use.
func startServer(
    name: String = "Server",
    in group: inout ThrowingTaskGroup<Void, any Error>,
    isolation: isolated (any Actor)? = #isolation,
    handler: @escaping @Sendable (Connection) async throws -> Void
) async throws -> UInt16 {
    let (ports, continuation) = AsyncStream.makeStream(of: UInt16.self)
    let communicator = Communicator(serviceType: "test", name: name)
    group.addTask {
        try await communicator.host(advertise: false, onStateChange: { state in
            if case .ready(let port?) = state { continuation.yield(port) }
        }, handler: handler)
    }
    for await port in ports { return port }
    throw CancellationError()
}

/// Reads everything a raw connection receives until the other side ends its stream. A
/// Communicate connection only ends its stream after both sides have said goodbye.
func readAll(_ channel: Channel) async throws -> Data {
    var data = Data()
    while true {
        let received = try await channel.receive(atLeast: 1, atMost: 1 << 20)
        data.append(received.content)
        if received.endOfStream { return data }
    }
}

extension Channel {
    func receive(exactly count: Int) async throws -> Received { try await receive(atLeast: count, atMost: count) }
}

/// Collects values reported from other tasks.
final class Log<Value: Sendable>: Sendable {
    private let storage = Mutex<[Value]>([])
    func append(_ value: Value) { storage.withLock { $0.append(value) } }
    var values: [Value] { storage.withLock { $0 } }
}

extension Data {
    /// The bytes that a string of hexadecimal digits stands for.
    init(hex: String) {
        self.init(stride(from: 0, to: hex.count, by: 2).map { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        })
    }
}

/// Reads a file in the repository's `testdata` folder.
func testData(_ name: String) throws -> Data {
    let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../testdata")
    return try Data(contentsOf: root.appending(path: name).standardized)
}

/// The values that `scripts/make-test-vectors.py` calculates.
struct EncryptionVectors: Decodable {
    struct KEM: Decodable {
        var seed, publicKey, ciphertext, sharedSecret: String

        /// Uses these values where a connection would use random ones.
        var fixed: NoiseKEM {
            NoiseKEM(
                makePrivateKey: { try .init(seedRepresentation: Data(hex: seed), publicKey: nil) },
                encapsulate: { _ in .init(sharedSecret: SymmetricKey(data: Data(hex: sharedSecret)), encapsulated: Data(hex: ciphertext)) }
            )
        }
    }

    struct Handshake: Decodable {
        var kem: KEM
        var initiatorIdentity, initiatorEphemeral, responderIdentity, responderEphemeral: String
        var initiatorPayload, responderPayload: String
        var messages: [String]
        var binding, initiatorSendKey, initiatorReceiveKey: String
    }

    struct Session: Decodable {
        var initiatorStream, responderStream: String
        var records: [String]
    }

    struct Code: Decodable {
        var code, generator, enteringScalar, showingScalar: String
        var enteringShare, showingShare, enteringProof, showingProof: String
    }

    var handshake: Handshake
    var session: Session
    var codes: [Code]

    static func load() throws -> EncryptionVectors {
        try JSONDecoder().decode(EncryptionVectors.self, from: testData("encryption.json"))
    }
}
