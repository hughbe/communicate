import CryptoKit
import Foundation
import Network
import Security
import Testing
@testable import Communicate

/// The curve that the published Noise test vectors use.
private enum NoiseX25519: NoiseCurve {
    static let name = "25519"
    static let publicKeyLength = 32
    static func makePrivateKey() -> Curve25519.KeyAgreement.PrivateKey { .init() }
    static func publicKey(of key: Curve25519.KeyAgreement.PrivateKey) -> Curve25519.KeyAgreement.PublicKey { key.publicKey }
    static func encode(_ key: Curve25519.KeyAgreement.PublicKey) -> Data { key.rawRepresentation }
    static func decode(_ data: Data) throws -> Curve25519.KeyAgreement.PublicKey { try .init(rawRepresentation: data) }
    static func sharedSecret(_ key: Curve25519.KeyAgreement.PrivateKey, _ other: Curve25519.KeyAgreement.PublicKey) throws -> SharedSecret {
        try key.sharedSecretFromKeyAgreement(with: other)
    }
}

private extension SymmetricKey {
    var bytes: Data { withUnsafeBytes { Data($0) } }
}

@Suite("Handshake")
struct HandshakeTests {
    @Test("The handshake gives the results published for the Noise framework")
    func publishedVector() throws {
        struct Vector: Decodable {
            struct Message: Decodable { var payload, ciphertext: String }
            var init_prologue, init_static, init_ephemeral, resp_static, resp_ephemeral, handshake_hash: String
            var messages: [Message]
        }
        let vector = try JSONDecoder().decode(Vector.self, from: testData("noise-xx-25519.json"))
        let prologue = Data(hex: vector.init_prologue)
        var initiator = NoiseHandshake<NoiseX25519>(
            role: .initiator, identity: try .init(rawRepresentation: Data(hex: vector.init_static)),
            prologue: prologue, ephemeral: try .init(rawRepresentation: Data(hex: vector.init_ephemeral)), kem: nil
        )
        var responder = NoiseHandshake<NoiseX25519>(
            role: .responder, identity: try .init(rawRepresentation: Data(hex: vector.resp_static)),
            prologue: prologue, ephemeral: try .init(rawRepresentation: Data(hex: vector.resp_ephemeral)), kem: nil
        )
        let payloads = vector.messages.map { Data(hex: $0.payload) }
        let expected = vector.messages.map { Data(hex: $0.ciphertext) }

        #expect(try initiator.writeFirst(payload: payloads[0]) == expected[0])
        #expect(try responder.readFirst(expected[0]) == payloads[0])
        #expect(try responder.writeSecond(payload: payloads[1]) == expected[1])
        #expect(try initiator.readSecond(expected[1]) == payloads[1])
        #expect(try initiator.writeThird(payload: payloads[2]) == expected[2])
        #expect(try responder.readThird(expected[2]) == payloads[2])

        var (first, second) = (initiator.finish(), responder.finish())
        #expect(first.binding == Data(hex: vector.handshake_hash))
        #expect(second.binding == first.binding)
        // The remaining messages take turns, starting with the responder.
        for index in 3..<vector.messages.count {
            if index % 2 == 1 {
                #expect(try second.sending.seal(payloads[index]) == expected[index])
                #expect(try first.receiving.open(expected[index]) == payloads[index])
            } else {
                #expect(try first.sending.seal(payloads[index]) == expected[index])
                #expect(try second.receiving.open(expected[index]) == payloads[index])
            }
        }
    }

    @Test("CryptoKit's ML-KEM agrees with a separate implementation")
    func kem() throws {
        let vector = try EncryptionVectors.load().handshake.kem
        let key = try MLKEM768.PrivateKey(seedRepresentation: Data(hex: vector.seed), publicKey: nil)
        #expect(key.publicKey.rawRepresentation == Data(hex: vector.publicKey))
        #expect(try key.decapsulate(Data(hex: vector.ciphertext)).bytes == Data(hex: vector.sharedSecret))
    }

    @Test("An ML-KEM key with numbers that are too large is refused")
    func invalidKEMKey() throws {
        var initiator = NoiseHandshake<NoiseP256>(role: .initiator, identity: .init(), prologue: WireProtocol.prologue)
        var responder = NoiseHandshake<NoiseP256>(role: .responder, identity: .init(), prologue: WireProtocol.prologue)
        var first = try initiator.writeFirst()
        first.replaceSubrange(65..<68, with: [0xFF, 0xFF, 0xFF])
        #expect(throws: ProtocolError.malformedFrame) {
            _ = try responder.readFirst(first)
            _ = try responder.writeSecond(payload: Data())
        }
    }

    @Test("The ML-KEM secret protects the connection, not only the elliptic curve")
    func kemSecretMatters() throws {
        // Both sides have the same elliptic curve secrets but different ML-KEM secrets.
        let other = NoiseKEM(encapsulate: { key in
            KEM.EncapsulationResult(sharedSecret: SymmetricKey(size: .bits256), encapsulated: try key.encapsulate().encapsulated)
        })
        var initiator = NoiseHandshake<NoiseP256>(role: .initiator, identity: .init(), prologue: WireProtocol.prologue)
        var responder = NoiseHandshake<NoiseP256>(role: .responder, identity: .init(), prologue: WireProtocol.prologue, kem: other)
        _ = try responder.readFirst(initiator.writeFirst())
        let second = try responder.writeSecond(payload: Data())
        #expect(throws: ProtocolError.decryptionFailed) { try initiator.readSecond(second) }
    }

    @Test("The P-256 handshake agrees with a separate implementation")
    func ownVector() throws {
        let vector = try EncryptionVectors.load().handshake
        func handshake(_ role: NoiseHandshake<NoiseP256>.Role, _ identity: String, _ ephemeral: String) throws -> NoiseHandshake<NoiseP256> {
            NoiseHandshake(
                role: role, identity: try .init(x963Representation: Data(hex: identity)),
                prologue: WireProtocol.prologue, ephemeral: try .init(x963Representation: Data(hex: ephemeral)),
                kem: vector.kem.fixed
            )
        }
        var initiator = try handshake(.initiator, vector.initiatorIdentity, vector.initiatorEphemeral)
        var responder = try handshake(.responder, vector.responderIdentity, vector.responderEphemeral)
        let messages = vector.messages.map { Data(hex: $0) }
        #expect(try initiator.writeFirst() == messages[0])
        #expect(try responder.readFirst(messages[0]).isEmpty)
        #expect(try responder.writeSecond(payload: Data(hex: vector.responderPayload)) == messages[1])
        #expect(try initiator.readSecond(messages[1]) == Data(hex: vector.responderPayload))
        #expect(try initiator.writeThird(payload: Data(hex: vector.initiatorPayload)) == messages[2])
        #expect(try responder.readThird(messages[2]) == Data(hex: vector.initiatorPayload))
        let (first, second) = (initiator.finish(), responder.finish())
        #expect(first.binding == Data(hex: vector.binding) && second.binding == first.binding)
        #expect(first.sending.key.bytes == Data(hex: vector.initiatorSendKey) && second.receiving.key.bytes == first.sending.key.bytes)
        #expect(first.receiving.key.bytes == Data(hex: vector.initiatorReceiveKey) && second.sending.key.bytes == first.receiving.key.bytes)
    }

    @Test("Changing any byte of a handshake message makes the handshake fail")
    func tampering() throws {
        for changed in 0..<3 {
            for position in [0, 1, 40, 64, 70, 108, 150, 173, 600, 1168, 1185, 1248] {
                var initiator = NoiseHandshake<NoiseP256>(role: .initiator, identity: .init(), prologue: WireProtocol.prologue)
                var responder = NoiseHandshake<NoiseP256>(role: .responder, identity: .init(), prologue: WireProtocol.prologue)
                func pass(_ message: Data, _ number: Int) -> Data {
                    guard number == changed else { return message }
                    var message = message
                    message[position % message.count] ^= 1
                    return message
                }
                #expect(throws: ProtocolError.self, "message \(changed), byte \(position)") {
                    _ = try responder.readFirst(pass(initiator.writeFirst(), 0))
                    _ = try initiator.readSecond(pass(responder.writeSecond(payload: Data(count: 13)), 1))
                    _ = try responder.readThird(pass(initiator.writeThird(payload: Data(count: 13)), 2))
                }
            }
        }
    }

    @Test("Sides that disagree about the protocol version can't finish the handshake")
    func prologue() throws {
        var initiator = NoiseHandshake<NoiseP256>(role: .initiator, identity: .init(), prologue: Data("communicate 2".utf8))
        var responder = NoiseHandshake<NoiseP256>(role: .responder, identity: .init(), prologue: WireProtocol.prologue)
        _ = try responder.readFirst(initiator.writeFirst())
        let second = try responder.writeSecond(payload: Data())
        #expect(throws: ProtocolError.decryptionFailed) { try initiator.readSecond(second) }
    }

    @Test("Records that are changed, repeated, dropped or reordered are refused")
    func records() throws {
        let key = SymmetricKey(size: .bits256)
        var sender = NoiseCipher(key: key)
        let frames = (0..<3).map { WireProtocol.frame(.chunk, Data([0, 0, 0, 1, $0])) }
        let records = try frames.map { try RecordWriter.records(of: $0, cipher: &sender) }

        func read(_ records: [Data]) throws -> Int {
            var decoder = FrameDecoder(cipher: NoiseCipher(key: key))
            records.forEach { decoder.add($0) }
            var count = 0
            while try decoder.next() != nil { count += 1 }
            return count
        }
        #expect(try read(records) == 3)
        #expect(throws: ProtocolError.decryptionFailed) { try read([records[0], records[0]]) }
        #expect(throws: ProtocolError.decryptionFailed) { try read([records[0], records[2]]) }
        #expect(throws: ProtocolError.decryptionFailed) { try read([records[1], records[0]]) }
        var changed = records[0]
        changed[changed.count - 1] ^= 1
        #expect(throws: ProtocolError.decryptionFailed) { try read([changed]) }
    }

    @Test("Frames of every size around a record's limit survive, whatever pieces they arrive in")
    func recordSizes() throws {
        let key = SymmetricKey(size: .bits256)
        for size in [0, 1, WireProtocol.maximumRecordContent - 6, WireProtocol.maximumRecordContent - 5, WireProtocol.maximumRecordContent, 262_148] {
            var cipher = NoiseCipher(key: key)
            let value = Data((0..<size).map { UInt8(truncatingIfNeeded: $0) })
            let bytes = try RecordWriter.records(of: WireProtocol.frame(.chunk, value) + WireProtocol.frame(.goodbye, Data()), cipher: &cipher)
            var decoder = FrameDecoder(cipher: NoiseCipher(key: key))
            var frames: [(WireProtocol.FrameType, Data)] = []
            for start in stride(from: 0, to: bytes.count, by: 1009) {
                decoder.add(Data(bytes[start..<min(start + 1009, bytes.count)]))
                while let frame = try decoder.next() { frames.append(frame) }
            }
            #expect(frames.map(\.0) == [.chunk, .goodbye])
            #expect(frames.first?.1 == value)
        }
    }
}

@Suite("Code exchange")
struct CodeExchangeTests {
    let binding = Data(SHA256.hash(data: Data("connection".utf8)))

    @Test("The calculation agrees with a separate implementation")
    func vectors() throws {
        let vectors = try EncryptionVectors.load()
        let binding = Data(hex: vectors.handshake.binding)
        for vector in vectors.codes {
            #expect(try CodeExchange.generator(code: vector.code, binding: binding).x963Representation.dropFirst().prefix(32) == Data(hex: vector.generator))
            let types = try CodeExchange(code: vector.code, role: .typesCode, binding: binding, secret: .init(x963Representation: Data(hex: vector.enteringScalar)))
            let shows = try CodeExchange(code: vector.code, role: .showsCode, binding: binding, secret: .init(x963Representation: Data(hex: vector.showingScalar)))
            #expect(types.share == Data(hex: vector.enteringShare))
            #expect(shows.share == Data(hex: vector.showingShare))
            #expect(try types.proof(for: shows.share).value == Data(hex: vector.enteringProof))
            #expect(try shows.proof(for: types.share).value == Data(hex: vector.showingProof))
        }
    }

    /// Whether each side accepts the other's proof.
    private func outcome(_ types: CodeExchange, _ shows: CodeExchange) throws -> [Bool] {
        let (first, second) = (try types.proof(for: shows.share), try shows.proof(for: types.share))
        return [second.matches(first.value), first.matches(second.value)]
    }

    @Test("Both sides accept the same code on the same connection, and nothing else")
    func outcomes() throws {
        let other = Data(SHA256.hash(data: Data("another connection".utf8)))
        #expect(try outcome(.init(code: "123456", role: .typesCode, binding: binding), .init(code: "123456", role: .showsCode, binding: binding)) == [true, true])
        #expect(try outcome(.init(code: "123457", role: .typesCode, binding: binding), .init(code: "123456", role: .showsCode, binding: binding)) == [false, false])
        #expect(try outcome(.init(code: "123456", role: .typesCode, binding: other), .init(code: "123456", role: .showsCode, binding: binding)) == [false, false])
    }

    @Test("Sending a device's own values back to it proves nothing")
    func reflection() throws {
        for role in [CodeExchange.Role.typesCode, .showsCode] {
            let exchange = try CodeExchange(code: "123456", role: role, binding: binding)
            let proof = try exchange.proof(for: exchange.share)
            #expect(!proof.matches(proof.value))
        }
    }

    @Test("Values that aren't points on the curve are refused")
    func invalidShares() throws {
        let exchange = try CodeExchange(code: "123456", role: .showsCode, binding: binding)
        let notOnCurve = (UInt8.min ... .max).map { Data(count: 31) + [$0] }.filter {
            (try? P256.KeyAgreement.PublicKey(compressedRepresentation: Data([2]) + $0)) == nil
        }
        #expect(notOnCurve.count > 100)
        for share in [Data(), Data(count: 31), Data(count: 33), Data(repeating: 0xFF, count: 32)] + notOnCurve.prefix(5) {
            #expect(throws: CodeExchangeError.invalidShare) { try exchange.proof(for: share) }
        }
    }
}

@Suite("Encrypted connections", .timeLimit(.minutes(1)))
struct EncryptedConnectionTests {
    /// Passes bytes between a client and a server on `port`, as the network does, and lets a test
    /// see and change them. `change` gets the bytes that go to the server.
    private func startProxy(
        to port: UInt16,
        in group: inout ThrowingTaskGroup<Void, any Error>,
        change: @escaping @Sendable (Data) -> Data
    ) async throws -> UInt16 {
        try await startRawServer(in: &group) { client in
            let server = NetworkConnection(to: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!)) { TCP() }
            try await withThrowingTaskGroup { directions in
                directions.addTask {
                    while true {
                        let received = try await client.receive(atLeast: 1, atMost: 1 << 16)
                        try await server.send(change(received.content), endOfStream: received.metadata.endOfStream)
                        if received.metadata.endOfStream { return }
                    }
                }
                directions.addTask {
                    while true {
                        let received = try await server.receive(atLeast: 1, atMost: 1 << 16)
                        try await client.send(received.content, endOfStream: received.metadata.endOfStream)
                        if received.metadata.endOfStream { return }
                    }
                }
                try await directions.waitForAll()
            }
        }
    }

    @Test("Someone watching the network sees neither the messages nor the devices' names")
    func watching() async throws {
        let seen = Log<Data>()
        let received = Log<String?>()
        try await withThrowingTaskGroup { group in
            let port = try await startServer(name: "Secret server", in: &group) { connection in
                for try await message in connection.messages { received.append(message.text) }
            }
            let proxy = try await startProxy(to: port, in: &group) { seen.append($0); return $0 }
            let connection = Connection(host: "127.0.0.1", port: proxy, localName: "Secret phone")
            #expect(try await connection.opened().name == "Secret server")
            try await connection.send(Message(contentType: .utf8PlainText, content: Data("hunter2".utf8), metadata: ["secretKey": "secretValue"]))
            await connection.finish()
            group.cancelAll()
        }
        #expect(received.values == ["hunter2"])
        let bytes = seen.values.reduce(Data(), +)
        #expect(bytes.range(of: Data("communicate".utf8)) != nil)
        for secret in ["hunter2", "Secret", "secretKey", "secretValue", "public.utf8"] {
            #expect(bytes.range(of: Data(secret.utf8)) == nil, "\(secret)")
        }
    }

    @Test("A message that was changed on the way is refused")
    func changing() async throws {
        let failure = Log<ProtocolError?>()
        try await withThrowingTaskGroup { group in
            let port = try await startServer(in: &group) { connection in
                do {
                    while let message = try await connection.receive() { Issue.record("Received \(message)") }
                } catch { failure.append(error as? ProtocolError) }
            }
            let messages = Log<Bool>()
            let proxy = try await startProxy(to: port, in: &group) { data in
                // Everything after the client's two handshake writes is a record.
                messages.append(true)
                guard messages.values.count > 2, !data.isEmpty else { return data }
                var data = Data(data)
                data[data.count - 1] ^= 1
                return data
            }
            let connection = Connection(host: "127.0.0.1", port: proxy)
            try await connection.opened()
            try await Task.sleep(for: .milliseconds(200))
            try await connection.send(.text("Pay 10"))
            while failure.values.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            group.cancelAll()
        }
        #expect(failure.values == [.decryptionFailed])
    }

    @Test("A device in the middle that passes everything on can't make a code match")
    func machineInTheMiddle() async throws {
        let mac = DeviceIdentity(), phone = DeviceIdentity(), attacker = DeviceIdentity()
        let code = "483920"
        let macAccepted = Log<Bool>()
        try await withThrowingTaskGroup { group in
            func start(_ communicator: Communicator, _ group: inout ThrowingTaskGroup<Void, any Error>, _ handler: @escaping @Sendable (Connection) async throws -> Void) async throws -> UInt16 {
                let (ports, continuation) = AsyncStream.makeStream(of: UInt16.self)
                group.addTask {
                    try await communicator.publish(advertise: false, onStateChange: { if case .ready(let port?) = $0 { continuation.yield(port) } }, handler: handler)
                }
                for await port in ports { return port }
                throw CancellationError()
            }

            // The Mac shows the code. It sends its proof even after a wrong one, to give the
            // attacker every chance.
            let macPort = try await start(Communicator(serviceType: "test", name: "Mac", identity: mac), &group) { connection in
                let exchange = try await connection.codeExchange(code: code, role: .showsCode)
                let share = try #require(try await connection.receive()).content
                try await connection.send(.data(exchange.share))
                let proof = try exchange.proof(for: share)
                macAccepted.append(proof.matches(try #require(try await connection.receive()).content))
                try await connection.send(.data(proof.value))
            }
            let attackerPort = try await start(Communicator(serviceType: "test", name: "Mac", identity: attacker), &group) { victim in
                let onward = Connection(host: "127.0.0.1", port: macPort, localName: "Phone", identity: attacker)
                for _ in 0..<2 {
                    try await onward.send(try #require(try await victim.receive()))
                    try await victim.send(try #require(try await onward.receive()))
                }
            }

            func tryToPair(port: UInt16) async throws -> (device: Connection.RemoteDevice, accepted: Bool) {
                let connection = Connection(host: "127.0.0.1", port: port, localName: "Phone", identity: phone)
                let exchange = try await connection.codeExchange(code: code, role: .typesCode)
                try await connection.send(.data(exchange.share))
                let proof = try exchange.proof(for: try #require(try await connection.receive()).content)
                try await connection.send(.data(proof.value))
                return (try await connection.opened(), proof.matches(try #require(try await connection.receive()).content))
            }

            let direct = try await tryToPair(port: macPort)
            #expect(direct.accepted && direct.device.identity == mac.publicIdentity)
            let intercepted = try await tryToPair(port: attackerPort)
            #expect(!intercepted.accepted && intercepted.device.identity == attacker.publicIdentity)
            #expect(intercepted.device.name == "Mac")
            #expect(macAccepted.values == [true, false])
            group.cancelAll()
        }
    }

    @Test("Each side learns the other's identity, which stays the same on later connections")
    func identities() async throws {
        let phone = DeviceIdentity()
        let seen = Log<PublicIdentity>()
        try await withThrowingTaskGroup { group in
            let port = try await startServer(in: &group) { connection in
                seen.append(try await connection.opened().identity)
            }
            var servers: Set<PublicIdentity> = []
            for _ in 0..<2 {
                let connection = Connection(host: "127.0.0.1", port: port, identity: phone)
                servers.insert(try await connection.opened().identity)
                await connection.finish()
            }
            #expect(servers.count == 1)
            group.cancelAll()
        }
        #expect(seen.values == [phone.publicIdentity, phone.publicIdentity])
    }

    @Test("Cancelling one of several sends leaves the others intact")
    func cancelledSend() async throws {
        let received = Log<String?>()
        try await withThrowingTaskGroup { group in
            let port = try await startServer(in: &group) { connection in
                while let message = try await connection.receive() { received.append(message.name) }
            }
            let connection = Connection(host: "127.0.0.1", port: port)
            for number in 0..<20 {
                let cancelled = Task { try await connection.send(.data(Data(count: 3_000_000), name: "cancelled")) }
                async let kept: Void = connection.send(.data(Data(count: 400_000), name: "\(number)"))
                try await Task.sleep(for: .microseconds(Int.random(in: 0...3000)))
                cancelled.cancel()
                _ = await cancelled.result
                try await kept
            }
            await connection.finish()
            group.cancelAll()
        }
        #expect(received.values.compactMap { $0 }.filter { $0 != "cancelled" } == (0..<20).map(String.init))
    }

    @Test("A device that never answers doesn't keep a connection waiting")
    func handshakeTimeout() async throws {
        try await withThrowingTaskGroup { group in
            let port = try await startRawServer(in: &group) { _ in try await Task.sleep(for: .seconds(40)) }
            let connection = Connection(host: "127.0.0.1", port: port)
            let start = ContinuousClock.now
            await #expect(throws: ProtocolError.handshakeTimedOut) { try await connection.send(.text("Hello")) }
            #expect(ContinuousClock.now - start < .seconds(20))
            group.cancelAll()
        }
    }

    @Test("The keychain returns the same identity until it is deleted")
    func keychain() throws {
        let service = "Communicate tests \(UUID())"
        defer { SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service] as CFDictionary) }
        let first = try DeviceIdentity.stored(in: service)
        #expect(try DeviceIdentity.stored(in: service).publicIdentity == first.publicIdentity)
        #expect(DeviceIdentity().publicIdentity != first.publicIdentity)
        let copy = try JSONDecoder().decode(PublicIdentity.self, from: JSONEncoder().encode(first.publicIdentity))
        #expect(copy == first.publicIdentity)
    }
}
