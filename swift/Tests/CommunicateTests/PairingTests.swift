import CryptoKit
import Foundation
import Network
import Testing
@testable import Communicate
@testable import CommunicateUI

@Suite("Pairing", .timeLimit(.minutes(1)))
@MainActor
struct PairingTests {
    /// A host that lets paired devices in and sends them a greeting.
    @MainActor
    final class Host {
        let identity: DeviceIdentity
        let devices: TrustedDevices
        let pairing: PairingHost
        let outcomes = Log<Result<TrustedDevice, any Error>>()
        var port: UInt16 = 0

        init(
            identity: DeviceIdentity = DeviceIdentity(),
            devices: TrustedDevices = TrustedDevices(defaults: nil),
            codeLifetime: Duration = .seconds(300)
        ) {
            self.identity = identity
            self.devices = devices
            pairing = PairingHost(trustedDevices: devices, codeLifetime: codeLifetime)
        }

        func start(in group: inout ThrowingTaskGroup<Void, any Error>) async throws {
            let (ports, continuation) = AsyncStream.makeStream(of: UInt16.self)
            let communicator = Communicator(serviceType: "test", name: "Host", identity: identity)
            let (pairing, outcomes) = (pairing, outcomes)
            group.addTask {
                try await communicator.host(advertise: false, onStateChange: { state in
                    if case .ready(let port?) = state { continuation.yield(port) }
                }) { connection in
                    do {
                        outcomes.append(.success(try await pairing.admit(connection)))
                    } catch {
                        outcomes.append(.failure(error))
                        throw error
                    }
                    try await connection.send(.text("Welcome"))
                    while try await connection.receive() != nil {}
                }
            }
            for await port in ports {
                self.port = port
                return
            }
        }

        /// The code of the only request, once there is one.
        func code() async throws -> String {
            try await waitUntil { !self.pairing.requests.isEmpty }
            return pairing.requests[0].code
        }

        func outcome(_ index: Int = 0) async throws -> Result<TrustedDevice, any Error> {
            try await waitUntil { self.outcomes.values.count > index }
            return outcomes.values[index]
        }
    }

    /// A device that connects to the host.
    @MainActor
    final class Client {
        let identity: DeviceIdentity
        let devices: TrustedDevices
        var requests: [CodeRequest] = []

        init(identity: DeviceIdentity = DeviceIdentity(), devices: TrustedDevices = TrustedDevices(defaults: nil)) {
            self.identity = identity
            self.devices = devices
        }

        func connect(_ port: UInt16, name: String = "Client") -> Connection {
            Communicator(serviceType: "test", name: name, identity: identity).connect(host: "127.0.0.1", port: port)
        }

        /// Connects and pairs, and returns the greeting. `codes` are typed in turn.
        @discardableResult
        func pair(_ port: UInt16, name: String = "Client", codes: @escaping @MainActor @Sendable (Int) async throws -> String) async throws -> String? {
            let connection = connect(port, name: name)
            try await connection.pair(using: devices) { request in
                self.requests.append(request)
                return try await codes(self.requests.count - 1)
            }
            let greeting = try await connection.receive()?.text
            await connection.finish()
            return greeting
        }
    }

    private func withHost(_ host: Host = Host(), _ body: (Host) async throws -> Void) async throws {
        try await withThrowingTaskGroup { group in
            try await host.start(in: &group)
            try await body(host)
            group.cancelAll()
        }
    }

    private static func wrong(_ code: String) -> String {
        code == "000000" ? "111111" : "000000"
    }

    private func expectFailure(_ error: PairingError, _ body: () async throws -> Void) async {
        await #expect(throws: error) { try await body() }
    }

    // MARK: Pairing

    @Test("The right code pairs both devices, and they don't need one next time")
    func pairsOnce() async throws {
        try await withHost { host in
            let client = Client()
            let greeting1 = try await client.pair(host.port, name: "Kitchen\niPad") { _ in try await host.code() }
            #expect(greeting1 == "Welcome")
            #expect(host.pairing.requests.isEmpty)
            #expect(host.devices.all.map(\.identity) == [client.identity.publicIdentity])
            #expect(host.devices.all[0].name == "Kitchen iPad")
            #expect(client.devices.all.map(\.identity) == [host.identity.publicIdentity])
            #expect(client.devices.all[0].name == "Host")

            let greeting2 = try await client.pair(host.port, name: "New Name") { _ in "" }
            #expect(greeting2 == "Welcome")
            #expect(client.requests.count == 1)
            #expect(host.devices.all.map(\.name) == ["New Name"])
        }
    }

    @Test("After pairing once, either device can connect to the other without a code")
    func bothWays() async throws {
        try await withHost { host in
            let client = Client()
            try await client.pair(host.port) { _ in try await host.code() }

            // The same two devices, with the one that accepted the connection now making it.
            try await withHost(Host(identity: client.identity, devices: client.devices)) { formerClient in
                let formerHost = Client(identity: host.identity, devices: host.devices)
                let greeting = try await formerHost.pair(formerClient.port) { _ in "" }
                #expect(greeting == "Welcome")
                #expect(formerHost.requests.isEmpty)
            }
        }
    }

    @Test("Three wrong codes end the connection, and a right one after a wrong one works")
    func wrongCodes() async throws {
        try await withHost { host in
            let client = Client()
            await expectFailure(.tooManyWrongCodes) {
                try await client.pair(host.port) { _ in Self.wrong(try await host.code()) }
            }
            #expect(client.requests.map(\.attemptsLeft) == [3, 2, 1])
            #expect(client.requests.map(\.isRetry) == [false, true, true])
            let outcome = try await host.outcome()
            #expect(throws: PairingError.tooManyWrongCodes) { try outcomeError(outcome) }
            #expect(host.devices.all.isEmpty && client.devices.all.isEmpty)

            let other = Client()
            try await other.pair(host.port) { index in
                let code = try await host.code()
                return index == 0 ? Self.wrong(code) : code
            }
            #expect(host.devices.all.count == 1)
        }
    }

    @Test("A device that only one side trusts needs a code", arguments: [true, false])
    func oneSidedTrust(hostForgets: Bool) async throws {
        try await withHost { host in
            let client = Client()
            try await client.pair(host.port) { _ in try await host.code() }
            if hostForgets { host.devices.remove(host.devices.all[0]) } else { client.devices.remove(client.devices.all[0]) }
            try await client.pair(host.port) { _ in try await host.code() }
            #expect(client.requests.count == 2)
            #expect(host.devices.all.count == 1 && client.devices.all.count == 1)
        }
    }

    // MARK: Giving up

    @Test("Declining tells the other device at once, while its user is typing")
    func declining() async throws {
        try await withHost { host in
            let client = Client()
            let declining = Task {
                _ = try await host.code()
                host.pairing.decline(host.pairing.requests[0])
                return host.pairing.requests.isEmpty
            }
            await expectFailure(.declined) {
                try await client.pair(host.port) { _ in
                    try await Task.sleep(for: .seconds(30))
                    return ""
                }
            }
            #expect(try await declining.value)
            let outcome = try await host.outcome()
            #expect(throws: PairingError.declined) { try outcomeError(outcome) }
        }
    }

    @Test("A code typed after the user declined isn't accepted")
    func declinedThenRight() async throws {
        try await withHost { host in
            let client = Client()
            await #expect(throws: PairingError.declined) {
                try await client.pair(host.port) { _ in
                    let code = try await host.code()
                    host.pairing.decline(host.pairing.requests[0])
                    return code
                }
            }
            #expect(host.devices.all.isEmpty && client.devices.all.isEmpty)
        }
    }

    @Test("Declining while a right code is being checked wins")
    func declinedDuringCheck() async throws {
        try await withHost { host in
            let connection = Client().connect(host.port)
            try await connection.sendPairing(.request(trusted: false))
            _ = try await connection.receivePairing()
            let exchange = try await connection.codeExchange(code: try await host.code(), role: .typesCode)
            try await connection.sendPairing(.share(exchange.share))
            guard case .share(let share) = try await connection.receivePairing() else { throw ProtocolError.malformedFrame }
            host.pairing.decline(host.pairing.requests[0])
            try await connection.sendPairing(.proof(exchange.proof(for: share).value))
            await #expect(throws: PairingError.declined) { _ = try await connection.receivePairing() }
            let outcome = try await host.outcome()
            #expect(throws: PairingError.declined) { try outcomeError(outcome) }
            #expect(host.devices.all.isEmpty)
        }
    }

    @Test("A code expires")
    func expiry() async throws {
        try await withHost(Host(codeLifetime: .milliseconds(200))) { host in
            await expectFailure(.expired) {
                try await Client().pair(host.port) { _ in
                    try await Task.sleep(for: .seconds(30))
                    return ""
                }
            }
            #expect(host.pairing.requests.isEmpty)
        }
    }

    @Test("When the user cancels, the code disappears from the host")
    func cancelling() async throws {
        struct GaveUp: Error {}
        try await withHost { host in
            await #expect(throws: GaveUp.self) {
                try await Client().pair(host.port) { _ in
                    _ = try await host.code()
                    throw GaveUp()
                }
            }
            let outcome = try await host.outcome()
            #expect(throws: PairingError.stopped) { try outcomeError(outcome) }
            #expect(host.pairing.requests.isEmpty)
        }
    }

    @Test("Cancelling the task that pairs doesn't leave anything waiting")
    func cancelledTask() async throws {
        try await withHost { host in
            let prompt = PairingPrompt()
            let connection = Client().connect(host.port)
            let pairing = Task { try await prompt.pair(connection, using: TrustedDevices(defaults: nil)) }
            try await waitUntil { prompt.request != nil }
            pairing.cancel()
            await #expect(throws: (any Error).self) { try await pairing.value }
            #expect(prompt.request == nil)
        }
    }

    // MARK: Limits

    @Test("Ten wrong codes stop new devices from pairing, but trusted ones can still connect")
    func wrongCodeLimit() async throws {
        try await withHost { host in
            let friend = Client()
            try await friend.pair(host.port) { _ in try await host.code() }
            for _ in 0..<3 {
                await expectFailure(.tooManyWrongCodes) {
                    try await Client().pair(host.port) { _ in Self.wrong(try await host.code()) }
                }
            }
            // The tenth wrong code is this client's first, so its second isn't checked. The right
            // code that the friend typed doesn't count.
            let tenth = Client()
            await expectFailure(.unavailable) {
                try await tenth.pair(host.port) { _ in Self.wrong(try await host.code()) }
            }
            #expect(tenth.requests.count == 2)
            // The host doesn't show a code to the next one.
            let late = Client()
            await expectFailure(.unavailable) { try await late.pair(host.port) { _ in "" } }
            #expect(late.requests.isEmpty)
            let greeting3 = try await friend.pair(host.port) { _ in "" }
            #expect(greeting3 == "Welcome")
        }
    }

    @Test("Only three devices can wait at once, and a device that asks again replaces its request")
    func requestLimit() async throws {
        try await withHost { host in
            let clients = (0..<3).map { _ in Client() }
            let waiting = clients.map { client in
                Task {
                    try await client.pair(host.port) { _ in
                        try await Task.sleep(for: .seconds(30))
                        return ""
                    }
                }
            }
            try await waitUntil { host.pairing.requests.count == 3 }
            await expectFailure(.unavailable) { try await Client().pair(host.port) { _ in "" } }

            let before = Set(host.pairing.requests.map(\.id))
            try await clients[0].pair(host.port) { _ in
                try await waitUntil { Set(host.pairing.requests.map(\.id)) != before }
                return host.pairing.requests.last!.code
            }
            await #expect(throws: PairingError.expired) { try await waiting[0].value }
            #expect(host.pairing.requests.count == 2)
            waiting.forEach { $0.cancel() }
        }
    }

    @Test("Turning off new devices refuses strangers only")
    func acceptsNewDevices() async throws {
        try await withHost { host in
            let friend = Client()
            try await friend.pair(host.port) { _ in try await host.code() }
            host.pairing.acceptsNewDevices = false
            await expectFailure(.unavailable) { try await Client().pair(host.port) { _ in "" } }
            let greeting4 = try await friend.pair(host.port) { _ in "" }
            #expect(greeting4 == "Welcome")
        }
    }

    // MARK: Devices that misbehave

    @Test("A device that hangs up in the middle of an attempt has used it")
    func abandonedAttempts() async throws {
        try await withHost { host in
            for _ in 0..<PairingHost.wrongCodeLimit {
                let connection = Client().connect(host.port)
                try await connection.sendPairing(.request(trusted: false))
                guard case .codeNeeded = try await connection.receivePairing() else { throw ProtocolError.malformedFrame }
                let exchange = try await connection.codeExchange(code: "123456", role: .typesCode)
                try await connection.sendPairing(.share(exchange.share))
                guard case .share = try await connection.receivePairing() else { throw ProtocolError.malformedFrame }
                await connection.finish()
            }
            await expectFailure(.unavailable) { try await Client().pair(host.port) { _ in "" } }
        }
    }

    @Test("Claiming to be trusted, skipping the code or sending messages first doesn't let a device in")
    func shortcuts() async throws {
        try await withHost { host in
            let claims = Client().connect(host.port)
            try await claims.sendPairing(.request(trusted: true))
            #expect(try await claims.receivePairing() == .codeNeeded(attemptsLeft: 3))
            // A proof without an exchange.
            try await claims.sendPairing(.proof(Data(repeating: 0, count: 32)))
            await #expect(throws: PairingError.stopped) { try await claims.receivePairing() }
            let outcome = try await host.outcome()
            #expect(throws: ProtocolError.malformedFrame) { try outcomeError(outcome) }

            let sends = Client().connect(host.port)
            try await sends.send(.text("Let me in"))
            // It finds out that the message was ignored, whether or not it receives.
            #expect(await sends.finish() == false)
            let outcome1 = try await host.outcome(1)
            #expect(throws: PairingError.notPaired) { try outcomeError(outcome1) }

            let sendsLater = Client().connect(host.port)
            try await sendsLater.sendPairing(.request(trusted: false))
            _ = try await sendsLater.receivePairing()
            try await sendsLater.send(.text("Let me in"))
            let outcome2 = try await host.outcome(2)
            #expect(throws: PairingError.notPaired) { try outcomeError(outcome2) }

            let receives = Client().connect(host.port)
            try await receives.send(.data(Data(count: 1_000_000)))
            await receives.close()
            await #expect(throws: ProtocolError.unexpectedPairing) { try await receives.receive() }
            #expect(await receives.finish() == false)
            let outcome3 = try await host.outcome(3)
            #expect(throws: PairingError.notPaired) { try outcomeError(outcome3) }
            #expect(host.devices.all.isEmpty && host.pairing.requests.isEmpty)
        }
    }

    /// Pairs with a host that `handler` imitates.
    private func pairWithImpostor(_ client: Client, code: String = "123456", handler: @escaping @Sendable (Connection) async throws -> Void) async throws {
        try await withImpostor(handler) { port in try await client.pair(port) { _ in code } }
    }

    private func withImpostor(_ handler: @escaping @Sendable (Connection) async throws -> Void, body: (UInt16) async throws -> Void) async throws {
        try await withThrowingTaskGroup { group in
            let port = try await startServer(name: "Host", in: &group, handler: handler)
            defer { group.cancelAll() }
            try await body(port)
        }
    }

    @Test("A host that doesn't know the code isn't trusted, whatever it answers")
    func impostors() async throws {
        let client = Client()
        await expectFailure(.unverified) {
            try await pairWithImpostor(client) { connection in
                _ = try await connection.receivePairing()
                try await connection.sendPairing(.codeNeeded(attemptsLeft: 3))
                guard case .share(let share) = try await connection.receivePairing() else { return }
                let exchange = try await connection.codeExchange(code: "654321", role: .showsCode)
                let proof = try exchange.proof(for: share)
                try await connection.sendPairing(.share(exchange.share))
                _ = try await connection.receivePairing()
                try await connection.sendPairing(.proof(proof.value))
            }
        }
        // It can't say that no code is needed, or go on asking for codes.
        await #expect(throws: ProtocolError.malformedFrame) {
            try await pairWithImpostor(client) { connection in
                _ = try await connection.receivePairing()
                try await connection.sendPairing(.accepted)
                while true { _ = try await connection.receivePairing() }
            }
        }
        client.requests = []
        await expectFailure(.tooManyWrongCodes) {
            try await pairWithImpostor(client) { connection in
                _ = try await connection.receivePairing()
                try await connection.sendPairing(.codeNeeded(attemptsLeft: 1000))
                while true {
                    _ = try await connection.receivePairing()
                    let exchange = try await connection.codeExchange(code: "654321", role: .showsCode)
                    try await connection.sendPairing(.share(exchange.share))
                    _ = try await connection.receivePairing()
                    try await connection.sendPairing(.wrongCode(attemptsLeft: 999))
                }
            }
        }
        #expect(client.requests.map(\.attemptsLeft) == [3, 2, 1])
        #expect(client.devices.all.isEmpty)
    }

    @Test("A device in between that passes everything along can't pair with either side")
    func relay() async throws {
        try await withHost { host in
            let client = Client()
            let attacker = DeviceIdentity()
            let port = host.port
            await expectFailure(.tooManyWrongCodes) {
                try await withImpostor { victim in
                    let onward = Communicator(serviceType: "test", name: "Client", identity: attacker).connect(host: "127.0.0.1", port: port)
                    try await withThrowingTaskGroup { group in
                        group.addTask { while true { try await onward.sendPairing(victim.receivePairing()) } }
                        group.addTask { while true { try await victim.sendPairing(onward.receivePairing()) } }
                        try await group.waitForAll()
                    }
                } body: { impostor in
                    // The user reads the right code from the real host each time.
                    try await client.pair(impostor) { _ in try await host.code() }
                }
            }
            #expect(client.requests.count == 3)
            #expect(client.devices.all.isEmpty && host.devices.all.isEmpty)
        }
    }

    @Test("An app that pairs and one that doesn't get an error, not silence")
    func onlyOneSidePairs() async throws {
        try await withThrowingTaskGroup { group in
            let errors = Log<any Error>()
            let port = try await startServer(in: &group) { connection in
                do { _ = try await connection.receive() } catch { errors.append(error) }
            }
            await #expect(throws: PairingError.notPaired) { try await Client().pair(port) { _ in "" } }
            #expect(errors.values.first as? ProtocolError == .unexpectedPairing)
            group.cancelAll()
        }
    }

    // MARK: Saving and showing

    @Test("Trusted devices are saved, and removing one is too")
    func saving() throws {
        let suite = "communicate-tests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let devices = TrustedDevices(defaults: defaults)
        let device = devices.add(TrustedDevice(identity: DeviceIdentity().publicIdentity, name: "Phone"))
        let other = devices.add(TrustedDevice(identity: DeviceIdentity().publicIdentity, name: "Tablet"))
        #expect(TrustedDevices(defaults: defaults).all == [device, other])
        #expect(TrustedDevices(defaults: defaults, key: "other").all.isEmpty)
        devices.remove(device)
        #expect(TrustedDevices(defaults: defaults).all == [other])
    }

    @Test("Names are made safe to show", arguments: [
        ("Zoë’s iPhone 🎹", "Zoë’s iPhone 🎹"),
        ("  Two\r\nlines\u{2028}here ", "Two lines here"),
        ("\u{202E}drawkcab", "drawkcab"),
        ("👩‍👩‍👧 family", "👩‍👩‍👧 family"),
        ("\n\u{200B}", "Unnamed device"),
        (String(repeating: "é", count: 100), String(repeating: "é", count: 64)),
    ])
    func names(name: String, shown: String) {
        #expect(RemoteDevice(name: name, identity: DeviceIdentity().publicIdentity).name == shown)
    }

    @Test("Digits are read from whatever the user typed", arguments: [
        ("123456", "123456"), ("123 456", "123456"), (" 12-34-56\n", "123456"), ("١٢٣٤٥٦", "123456"), ("½abc", ""),
    ])
    func digits(typed: String, digits: String) {
        #expect(Pairing.digits(in: typed) == digits)
    }

    @Test("Pairing frames have the documented JSON", arguments: [
        (PairingMessage.request(trusted: true), #"{"trusted":true,"type":"request"}"#),
        (.request(trusted: true, canEnterCode: false), #"{"canEnterCode":false,"trusted":true,"type":"request"}"#),
        (.accepted, #"{"type":"accepted"}"#),
        (.codeNeeded(attemptsLeft: 3), #"{"attemptsLeft":3,"type":"codeNeeded"}"#),
        (.share(Data([1, 2, 255])), #"{"type":"share","value":"AQL/"}"#),
        (.proof(Data([1, 2, 255])), #"{"type":"proof","value":"AQL/"}"#),
        (.wrongCode(attemptsLeft: 0), #"{"attemptsLeft":0,"type":"wrongCode"}"#),
        (.refused(.declined), #"{"reason":"declined","type":"refused"}"#),
        (.refused(.notTrusted), #"{"reason":"notTrusted","type":"refused"}"#),
        (.refused(.notPaired), #"{"reason":"notPaired","type":"refused"}"#),
    ])
    func json(message: PairingMessage, json: String) throws {
        #expect(String(decoding: try WireProtocol.makeEncoder().encode(message), as: UTF8.self) == json)
        #expect(try JSONDecoder().decode(PairingMessage.self, from: Data(json.utf8)) == message)
    }

    @Test("A reason that this version doesn't know is still a refusal")
    func unknownReason() throws {
        let message = try JSONDecoder().decode(PairingMessage.self, from: Data(#"{"type":"refused","reason":"new"}"#.utf8))
        #expect(message == .refused(.unavailable))
    }

    // MARK: CommunicateUI

    @Test("A session pairs through its prompt before a connection counts as open")
    func session() async throws {
        let host = CommunicationSession(serviceType: "test", name: "Host", identity: DeviceIdentity(), trustedDevices: TrustedDevices(defaults: nil))
        host.startHosting()
        defer { host.stop() }
        try await waitUntil { if case .ready(.some) = host.hostingState { true } else { false } }
        guard case .ready(let port?) = host.hostingState else { return }
        let prompt = PairingPrompt()
        let connection = Client().connect(port)
        let pairing = Task { try await prompt.pair(connection, using: TrustedDevices(defaults: nil)) }

        try await waitUntil { prompt.request != nil && host.pairingHost?.requests.isEmpty == false }
        #expect(host.connections.isEmpty)
        let code = try #require(host.pairingHost?.requests.first?.code)
        prompt.submit(Self.wrong(code))
        #expect(prompt.isChecking)
        try await waitUntil { prompt.request?.isRetry == true }
        #expect(!prompt.isChecking)
        prompt.submit(code)
        #expect(try await pairing.value.name == "Host")
        #expect(prompt.request == nil && !prompt.isChecking)
        try await waitUntil { host.connections.count == 1 }
        await connection.close()
    }

    @Test("A session connects by address, and the connection is pending until it pairs")
    func connectByAddress() async throws {
        let host = CommunicationSession(serviceType: "test", name: "Host", identity: DeviceIdentity(), trustedDevices: TrustedDevices(defaults: nil))
        let guest = CommunicationSession(serviceType: "test", name: "Guest", identity: DeviceIdentity(), trustedDevices: TrustedDevices(defaults: nil))
        host.startHosting()
        defer { host.stop() }
        try await waitUntil { if case .ready(.some) = host.hostingState { true } else { false } }
        guard case .ready(let port?) = host.hostingState else { return }

        let connection = guest.connect(host: "127.0.0.1", port: port)
        try await waitUntil { guest.pairingPrompt.request != nil && host.pairingHost?.requests.isEmpty == false }
        #expect(guest.pendingConnections == [connection])
        #expect(guest.connections.isEmpty)
        guest.pairingPrompt.submit(try #require(host.pairingHost?.requests.first?.code))
        try await waitUntil { guest.connections == [connection] }
        #expect(guest.pendingConnections.isEmpty)
        #expect(guest.lastError == nil)
        guest.disconnect(connection)
        try await waitUntil { guest.connections.isEmpty }
    }

    @Test("Disconnecting a pending connection cancels it, whether or not the device has answered", arguments: [true, false])
    func cancelPending(answers: Bool) async throws {
        try await withThrowingTaskGroup { group in
            let host = CommunicationSession(serviceType: "test", name: "Host", identity: DeviceIdentity(), trustedDevices: TrustedDevices(defaults: nil))
            host.startHosting()
            defer { host.stop() }
            try await waitUntil { if case .ready(.some) = host.hostingState { true } else { false } }
            guard case .ready(let hostPort?) = host.hostingState else { return }
            let silentPort = try await startRawServer(in: &group) { _ in try await Task.sleep(for: .seconds(60)) }

            let guest = CommunicationSession(serviceType: "test", name: "Guest", identity: DeviceIdentity(), trustedDevices: TrustedDevices(defaults: nil))
            let connection = guest.connect(host: "127.0.0.1", port: answers ? hostPort : silentPort)
            if answers {
                try await waitUntil { guest.pairingPrompt.request != nil }
            } else {
                try await waitUntil { guest.pendingConnections == [connection] }
                try await Task.sleep(for: .milliseconds(200))
                #expect(guest.pendingConnections == [connection])
            }
            let start = ContinuousClock.now
            guest.disconnect(connection)
            try await waitUntil { guest.pendingConnections.isEmpty }
            #expect(start.duration(to: .now) < .seconds(5))
            #expect(guest.connections.isEmpty)
            #expect(guest.pairingPrompt.request == nil)
            #expect(guest.lastError == nil)
            group.cancelAll()
        }
    }
}

private func outcomeError(_ outcome: Result<TrustedDevice, any Error>) throws {
    _ = try outcome.get()
}

/// Waits for something that happens in another task.
@MainActor
func waitUntil(_ condition: @MainActor () -> Bool) async throws {
    while !condition() { try await Task.sleep(for: .milliseconds(5)) }
}
