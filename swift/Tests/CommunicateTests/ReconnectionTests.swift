import Foundation
import Network
import Synchronization
import Testing
@testable import Communicate
import CommunicateUI

/// Passes bytes between a client and a server on this machine, and cuts them off when told to.
private final class Relay: Sendable {
    private struct State {
        var target: UInt16
        var isBlocked = false
        /// How many connections clients have made, including the ones that were blocked.
        var accepted = 0
        var cuts: [AsyncStream<Void>.Continuation] = []
    }

    private let state: Mutex<State>
    let port: UInt16

    /// Starts a relay to `target`. It runs until the group is cancelled.
    static func start(to target: UInt16, in group: inout ThrowingTaskGroup<Void, any Error>, isolation: isolated (any Actor)? = #isolation) async throws -> Relay {
        let (relays, continuation) = AsyncStream.makeStream(of: Relay.self)
        let port = try await startRawServer(in: &group) { client in
            for await relay in relays {
                continuation.yield(relay)
                try await relay.carry(client)
                return
            }
        }
        let relay = Relay(target: target, port: port)
        continuation.yield(relay)
        return relay
    }

    private init(target: UInt16, port: UInt16) {
        state = Mutex(State(target: target))
        self.port = port
    }

    var accepted: Int { state.withLock { $0.accepted } }

    /// Ends every connection without a goodbye. While `blocked` is true, new ones end at once.
    func cut(blocked: Bool = false) {
        let cuts = state.withLock { state in
            state.isBlocked = blocked
            defer { state.cuts = [] }
            return state.cuts
        }
        cuts.forEach { $0.finish() }
    }

    func unblock() { state.withLock { $0.isBlocked = false } }
    func redirect(to target: UInt16) { state.withLock { $0.target = target } }

    private func carry(_ client: NetworkConnection<TCP>) async throws {
        let (cut, continuation) = AsyncStream.makeStream(of: Void.self)
        let target = state.withLock { state -> UInt16? in
            state.accepted += 1
            guard !state.isBlocked else { return nil }
            state.cuts.append(continuation)
            return state.target
        }
        guard let target else { return }
        let server = NetworkConnection(to: .hostPort(host: "127.0.0.1", port: .init(rawValue: target)!)) { TCP() }
        await withTaskGroup { group in
            group.addTask {
                async let up: Void = Self.pipe(client, server)
                async let down: Void = Self.pipe(server, client)
                _ = await (up, down)
            }
            group.addTask { for await _ in cut {} }
            await group.next()
            group.cancelAll()
        }
    }

    private static func pipe(_ source: NetworkConnection<TCP>, _ destination: NetworkConnection<TCP>) async {
        while let received = try? await source.receive(atLeast: 1, atMost: 65536), !Task.isCancelled {
            try? await destination.send(received.content, endOfStream: received.metadata.endOfStream)
            if received.metadata.endOfStream || received.content.isEmpty { return }
        }
    }
}

private let quick = ReconnectionPolicy(maximumAttempts: 200, attemptTimeout: .seconds(5), maximumDelay: .milliseconds(20))

@MainActor
@Suite("Reconnecting a connection", .timeLimit(.minutes(1)))
struct ReconnectionTests {
    private let server = DeviceIdentity()
    private let client = DeviceIdentity()
    private let serverTrusts = TrustedDevices(defaults: nil)
    private let clientTrusts = TrustedDevices(defaults: nil)
    /// Every code that the server showed.
    private let codes = Log<String>()

    /// Starts a server that trusts the client and echoes messages.
    ///
    /// - Parameter onRefusal: Called with the reason when the server doesn't let a client in.
    private func startEcho(as identity: DeviceIdentity? = nil, port: UInt16? = nil, in group: inout ThrowingTaskGroup<Void, any Error>, onRefusal: @escaping @Sendable (any Error) -> Void = { _ in }) async throws -> UInt16 {
        let (ports, continuation) = AsyncStream.makeStream(of: UInt16.self)
        let host = PairingHost(trustedDevices: serverTrusts)
        Self.record(host, in: codes)
        let communicator = Communicator(serviceType: "test", name: "Server", identity: identity ?? server)
        group.addTask {
            try await communicator.host(advertise: false, port: port, onStateChange: { state in
                if case .ready(let port?) = state { continuation.yield(port) }
            }, handler: { connection in
                do { try await host.admit(connection) } catch { onRefusal(error); throw error }
                for try await message in connection.messages { try await connection.send(message) }
            })
        }
        for await port in ports { return port }
        throw CancellationError()
    }

    /// Adds the codes that `host` shows from now on to `codes`.
    private static func record(_ host: PairingHost, in codes: Log<String>) {
        withObservationTracking {
            host.requests.forEach { codes.append($0.code) }
        } onChange: {
            Task { @MainActor in record(host, in: codes) }
        }
    }

    private func trustEachOther() {
        serverTrusts.add(TrustedDevice(identity: client.publicIdentity, name: "Client"))
        clientTrusts.add(TrustedDevice(identity: server.publicIdentity, name: "Server"))
    }

    /// Connects, checks that messages come back, and waits for the connection to drop.
    private func connectAndDrop(_ relay: Relay, blocked: Bool = false) async throws -> Connection {
        let connection = Connection(host: "127.0.0.1", port: relay.port, localName: "Client", identity: client)
        try await connection.pair(using: clientTrusts) { _ in
            Issue.record("The client was asked for a code.")
            throw CancellationError()
        }
        try await expectEcho("before", on: connection)
        relay.cut(blocked: blocked)
        do {
            _ = try await connection.receive()
            Issue.record("The connection didn't drop.")
        } catch {
            #expect(Connection.isDrop(error), "\(error)")
        }
        return connection
    }

    private func expectEcho(_ text: String, on connection: Connection) async throws {
        try await connection.send(.text(text))
        #expect(try await connection.receive()?.text == text)
    }

    @Test("A dropped connection is made again without a code, as often as it drops")
    func dropped() async throws {
        trustEachOther()
        try await withThrowingTaskGroup { group in
            let relay = try await Relay.start(to: startEcho(in: &group), in: &group)
            var connection = try await connectAndDrop(relay)
            for round in 1...3 {
                let next = try await connection.reconnect(using: clientTrusts, policy: quick)
                #expect(next != connection)
                #expect(next.device?.identity == server.publicIdentity)
                try await expectEcho("round \(round)", on: next)
                relay.cut()
                await #expect(throws: (any Error).self) { try await next.receive() }
                connection = next
            }
            #expect(relay.accepted == 4)
            group.cancelAll()
        }
    }

    @Test("A connection that keeps dropping uses up the tries")
    func keepsDropping() async throws {
        try await withThrowingTaskGroup { group in
            // The other app fails each time, so every new connection drops at once.
            let port = try await startServer(in: &group) { _ in throw CocoaError(.fileNoSuchFile) }
            let attempts = Log<Int>()
            var connection = Connection(host: "127.0.0.1", port: port)
            var policy = quick
            policy.maximumAttempts = 4
            await #expect(throws: ReconnectionError.keepsDropping) {
                while true {
                    do {
                        while try await connection.receive() != nil {}
                        Issue.record("The connection ended without an error.")
                        return
                    } catch where Connection.isDrop(error) {}
                    connection = try await connection.reconnect(using: nil, policy: policy) { attempts.append($0) }
                }
            }
            #expect(attempts.values == [1, 2, 3, 4])
            group.cancelAll()
        }
    }

    @Test("It keeps trying until the device can be reached")
    func keepsTrying() async throws {
        trustEachOther()
        try await withThrowingTaskGroup { group in
            let relay = try await Relay.start(to: startEcho(in: &group), in: &group)
            let dropped = try await connectAndDrop(relay, blocked: true)
            let attempts = Mutex<[Int]>([])
            let connection = try await dropped.reconnect(using: clientTrusts, policy: quick) { attempt in
                attempts.withLock { $0.append(attempt) }
                if attempt == 4 { relay.unblock() }
            }
            #expect(attempts.withLock { $0 } == [1, 2, 3, 4])
            try await expectEcho("after", on: connection)
            group.cancelAll()
        }
    }

    @Test("It gives up after the last try")
    func givesUp() async throws {
        trustEachOther()
        try await withThrowingTaskGroup { group in
            let relay = try await Relay.start(to: startEcho(in: &group), in: &group)
            let dropped = try await connectAndDrop(relay, blocked: true)
            let policy = ReconnectionPolicy(maximumAttempts: 3, attemptTimeout: .seconds(5), maximumDelay: .milliseconds(10))
            do {
                _ = try await dropped.reconnect(using: clientTrusts, policy: policy)
                Issue.record("It connected.")
            } catch {
                #expect(Connection.isDrop(error), "\(error)")
            }
            #expect(relay.accepted == 4)
            group.cancelAll()
        }
    }

    @Test("A port that nothing listens on is tried again without waiting for the timeout")
    func refused() async throws {
        trustEachOther()
        try await withThrowingTaskGroup { group in
            let port = try await startEcho(in: &group)
            let connection = Connection(host: "127.0.0.1", port: port, localName: "Client", identity: client)
            try await connection.pair(using: clientTrusts) { _ in throw CancellationError() }
            try await expectEcho("before", on: connection)
            group.cancelAll()
            while (try? await connection.receive()) != nil {}
            let start = ContinuousClock.now
            let policy = ReconnectionPolicy(maximumAttempts: 3, attemptTimeout: .seconds(20), maximumDelay: .milliseconds(10))
            await #expect(throws: NWError.self) { try await connection.reconnect(using: clientTrusts, policy: policy) }
            #expect(start.duration(to: .now) < .seconds(10))
        }
    }

    @Test("A device that stops answering uses up one try at a time")
    func silent() async throws {
        trustEachOther()
        try await withThrowingTaskGroup { group in
            let relay = try await Relay.start(to: startEcho(in: &group), in: &group)
            let dropped = try await connectAndDrop(relay)
            relay.redirect(to: try await startRawServer(in: &group) { _ in try await Task.sleep(for: .seconds(60)) })
            let policy = ReconnectionPolicy(maximumAttempts: 2, attemptTimeout: .milliseconds(200), maximumDelay: .milliseconds(10))
            let attempts = Mutex<[Int]>([])
            await #expect(throws: ProtocolError.handshakeTimedOut) {
                try await dropped.reconnect(using: clientTrusts, policy: policy) { attempt in attempts.withLock { $0.append(attempt) } }
            }
            #expect(attempts.withLock { $0 } == [1, 2])
            group.cancelAll()
        }
    }

    @Test("A different device at the same address is refused, with or without pairing", arguments: [true, false])
    func differentDevice(pairs: Bool) async throws {
        trustEachOther()
        let other = DeviceIdentity()
        // Even one that this device trusts, because it isn't the one the user was talking to.
        clientTrusts.add(TrustedDevice(identity: other.publicIdentity, name: "Other"))
        try await withThrowingTaskGroup { group in
            let relay = try await Relay.start(to: startEcho(in: &group), in: &group)
            let dropped = try await connectAndDrop(relay)
            relay.redirect(to: try await startEcho(as: other, in: &group))
            await #expect(throws: ReconnectionError.differentDevice) {
                try await dropped.reconnect(using: pairs ? clientTrusts : nil, policy: quick)
            }
            #expect(relay.accepted == 2)
            group.cancelAll()
        }
    }

    @Test("Devices that no longer trust each other aren't paired again behind the user's back", arguments: [true, false])
    func forgotten(byServer: Bool) async throws {
        trustEachOther()
        try await withThrowingTaskGroup { group in
            let refusals = Mutex<[any Error]>([])
            let relay = try await Relay.start(to: startEcho(in: &group) { error in refusals.withLock { $0.append(error) } }, in: &group)
            let dropped = try await connectAndDrop(relay)
            let list = byServer ? serverTrusts : clientTrusts
            list.all.forEach(list.remove)
            await #expect(throws: ReconnectionError.pairingNeeded) { try await dropped.reconnect(using: clientTrusts, policy: quick) }
            #expect(relay.accepted == 2)
            #expect(list.all.isEmpty)
            try await waitUntil { refusals.withLock { !$0.isEmpty } }
            if byServer {
                #expect(refusals.withLock { $0.first as? PairingError } == .notTrusted)
            } else {
                // The client left before it asked to pair.
                #expect(refusals.withLock { $0.first as? ProtocolError } == .endedWithoutGoodbye)
            }
            // Nobody asked for a code, so the server mustn't have made one.
            #expect(codes.values.isEmpty)
            group.cancelAll()
        }
    }

    @Test("Only the device that made a connection can make it again")
    func accepted() async throws {
        try await withThrowingTaskGroup { group in
            let (errors, continuation) = AsyncStream.makeStream(of: ReconnectionError?.self)
            let port = try await startServer(in: &group) { connection in
                try await connection.opened()
                do { _ = try await connection.reconnect(using: nil) } catch { continuation.yield(error as? ReconnectionError) }
            }
            let connection = Connection(host: "127.0.0.1", port: port)
            #expect(try await connection.receive() == nil)
            for await error in errors {
                #expect(error == .notPossible)
                break
            }
            group.cancelAll()
        }
        await #expect(throws: ReconnectionError.notPossible) {
            try await Connection(host: "127.0.0.1", port: 1).reconnect(using: nil)
        }
    }

    @Test("Cancelling stops it during a wait and during a try", arguments: [true, false])
    func cancelled(whileWaiting: Bool) async throws {
        trustEachOther()
        try await withThrowingTaskGroup { group in
            let relay = try await Relay.start(to: startEcho(in: &group), in: &group)
            let dropped = try await connectAndDrop(relay, blocked: whileWaiting)
            if !whileWaiting {
                relay.redirect(to: try await startRawServer(in: &group) { _ in try await Task.sleep(for: .seconds(60)) })
            }
            let attempts = Mutex(0)
            let task = Task {
                try await dropped.reconnect(using: clientTrusts, policy: ReconnectionPolicy(attemptTimeout: .seconds(30))) { _ in
                    attempts.withLock { $0 += 1 }
                }
            }
            try await Task.sleep(for: .milliseconds(300))
            let before = attempts.withLock { $0 }
            let start = ContinuousClock.now
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(start.duration(to: .now) < .seconds(3))
            #expect(attempts.withLock { $0 } == before)
            group.cancelAll()
        }
    }

    @Test("The waits between tries grow to the maximum")
    func delays() {
        let policy = ReconnectionPolicy()
        #expect((1...8).map { policy.delay(beforeAttempt: $0) } == [0, 1, 2, 4, 8, 15, 15, 15].map { .seconds($0) })
        #expect(policy.delay(beforeAttempt: .max) == .seconds(15))
        #expect(!Connection.isDrop(CancellationError()))
        #expect(!Connection.isDrop(ProtocolError.decryptionFailed))
        #expect(Connection.isDrop(NWError.posix(.ECONNRESET)))
    }
}

@MainActor
@Suite("Reconnecting a session", .timeLimit(.minutes(1)))
struct SessionReconnectionTests {
    private let host = CommunicationSession(serviceType: "test", name: "Host", identity: DeviceIdentity(), trustedDevices: TrustedDevices(defaults: nil))
    private let guest = CommunicationSession(serviceType: "test", name: "Guest", identity: DeviceIdentity(), trustedDevices: TrustedDevices(defaults: nil))

    private func hostPort() async throws -> UInt16 {
        host.startHosting()
        try await waitUntil { if case .ready(.some) = host.hostingState { true } else { false } }
        guard case .ready(let port?) = host.hostingState else { throw CancellationError() }
        return port
    }

    /// Pairs the guest with the host through a relay.
    private func connect(in group: inout ThrowingTaskGroup<Void, any Error>) async throws -> Relay {
        guest.reconnectionPolicy = quick
        let relay = try await Relay.start(to: hostPort(), in: &group)
        guest.connect(host: "127.0.0.1", port: relay.port)
        try await waitUntil { guest.pairingPrompt.request != nil && host.pairingHost?.requests.isEmpty == false }
        guest.pairingPrompt.submit(try #require(host.pairingHost?.requests.first?.code))
        try await waitUntil { host.connections.count == 1 && guest.connections.count == 1 }
        return relay
    }

    /// Checks that the guest stops connecting through the relay.
    private func expectNoMoreTries(_ relay: Relay) async throws {
        // A try that was already on its way can still reach the relay, and that takes a while on a
        // busy machine. If the guest hadn't stopped, it would try every 20 ms and never be quiet.
        var isQuiet = false
        for _ in 0..<10 where !isQuiet {
            let accepted = relay.accepted
            try await Task.sleep(for: .milliseconds(500))
            isQuiet = relay.accepted == accepted
        }
        #expect(isQuiet)
    }

    /// Checks that the guest stops connecting and stays disconnected.
    private func expectNoReconnection(_ relay: Relay) async throws {
        try await expectNoMoreTries(relay)
        #expect(guest.connections.isEmpty)
        #expect(guest.reconnections.isEmpty)
    }

    @Test("A session connects again after each drop, and neither side reports an error")
    func dropped() async throws {
        try await withThrowingTaskGroup { group in
            let relay = try await connect(in: &group)
            for round in 1...3 {
                let old = try #require(guest.connections.first)
                relay.cut(blocked: true)
                try await waitUntil { guest.reconnections.first?.attempt ?? 0 > 1 }
                #expect(guest.reconnections.map(\.device.name) == ["Host"])
                #expect(guest.connections.isEmpty)
                relay.unblock()
                try await waitUntil { guest.connections.count == 1 && host.connections.count == 1 }
                #expect(guest.reconnections.isEmpty)
                #expect(guest.connections.first != old)
                await guest.send(.text("to host \(round)"))
                await host.send(.text("to guest \(round)"))
                try await waitUntil { host.log.contains { $0.message.text == "to host \(round)" && $0.direction == .received } }
                try await waitUntil { guest.log.contains { $0.message.text == "to guest \(round)" && $0.direction == .received } }
            }
            #expect(host.pairingHost?.requests.isEmpty == true)
            #expect(guest.lastError == nil && host.lastError == nil)

            // The session can still find and close the connection it made last.
            guest.disconnect(try #require(guest.connections.first))
            #expect(guest.connections.isEmpty)
            try await waitUntil { host.connections.isEmpty }
            try await expectNoReconnection(relay)
            #expect(guest.lastError == nil && host.lastError == nil)
            #expect(guest.events.map(\.kind) == [.connected] + Array(repeating: [.dropped, .reconnected], count: 3).joined() + [.disconnected])
            #expect(host.events.map(\.kind) == [.connected] + Array(repeating: [.dropped, .connected], count: 3).joined() + [.disconnectedByOtherDevice])
            group.cancelAll()
        }
    }

    @Test("A session doesn't connect again when the other device ends the connection", arguments: [true, false])
    func endedByHost(byStoppingHosting: Bool) async throws {
        try await withThrowingTaskGroup { group in
            let relay = try await connect(in: &group)
            if byStoppingHosting { host.stopHosting() } else { host.disconnect(try #require(host.connections.first)) }
            try await waitUntil { guest.connections.isEmpty && host.connections.isEmpty }
            try await expectNoReconnection(relay)
            #expect(guest.lastError == nil && host.lastError == nil)
            #expect(guest.events.map(\.kind) == [.connected, .disconnectedByOtherDevice])
            #expect(guest.events.map(\.device.name) == ["Host", "Host"])
            #expect(host.events.map(\.kind) == [.connected, .disconnected])
            group.cancelAll()
        }
    }

    @Test("Stopping hosting stops listening and withdraws codes at once")
    func stopHosting() async throws {
        let port = try await hostPort()
        // This device never answers the goodbye, and doesn't type the code either.
        let paired = DeviceIdentity()
        host.trustedDevices?.add(TrustedDevice(identity: paired.publicIdentity, name: "Silent"))
        let silent = Connection(host: "127.0.0.1", port: port, identity: paired)
        try await silent.sendPairing(.request(trusted: true))
        try await waitUntil { host.connections.count == 1 }
        let stranger = Connection(host: "127.0.0.1", port: port)
        try await stranger.sendPairing(.request(trusted: false))
        try await waitUntil { host.pairingHost?.requests.isEmpty == false }

        host.stopHosting()
        #expect(!host.isHosting)
        try await waitUntil { host.pairingHost?.requests.isEmpty == true && host.connections.isEmpty }
        try await Task.sleep(for: .milliseconds(300))
        let late = Connection(host: "127.0.0.1", port: port)
        await #expect(throws: (any Error).self) {
            try await Connection.withTimeout(.seconds(1)) { try await late.opened() }
        }
        withExtendedLifetime((silent, stranger)) {}
    }

    @Test("The user can stop it, and so can stopping the session", arguments: [true, false])
    func stopped(byCancelling: Bool) async throws {
        try await withThrowingTaskGroup { group in
            let relay = try await connect(in: &group)
            relay.cut(blocked: true)
            try await waitUntil { !guest.reconnections.isEmpty }
            if byCancelling { guest.cancel(try #require(guest.reconnections.first)) } else { guest.stop() }
            try await waitUntil { guest.reconnections.isEmpty }
            relay.unblock()
            try await expectNoReconnection(relay)
            #expect(guest.lastError == nil)
            group.cancelAll()
        }
    }

    @Test("The user is told once when the session gives up, or was told not to try", arguments: [true, false])
    func givesUp(tries: Bool) async throws {
        try await withThrowingTaskGroup { group in
            let relay = try await connect(in: &group)
            guest.reconnectionPolicy = tries ? ReconnectionPolicy(maximumAttempts: 2, maximumDelay: .milliseconds(10)) : nil
            relay.cut(blocked: true)
            try await waitUntil { guest.lastError != nil }
            #expect(relay.accepted == (tries ? 3 : 1))
            if tries { #expect(guest.lastError == "The connection to Host was lost.") }
            try await expectNoReconnection(relay)
            #expect(host.lastError == nil)
            group.cancelAll()
        }
    }

    @Test("A message that can't be sent because the connection dropped is reported")
    func sendAfterDrop() async throws {
        try await withThrowingTaskGroup { group in
            let relay = try await connect(in: &group)
            let dropped = try #require(guest.connections.first)
            relay.cut(blocked: true)
            try await waitUntil { !guest.reconnections.isEmpty }
            await guest.send(.text("lost"), to: dropped)
            #expect(guest.lastError == "The message wasn’t sent, because the connection to Host was lost.")
            #expect(guest.log.isEmpty)
            group.cancelAll()
        }
    }

    @Test("Connecting by hand replaces an attempt to connect again")
    func byHand() async throws {
        try await withThrowingTaskGroup { group in
            let relay = try await connect(in: &group)
            guard case .ready(let port?) = host.hostingState else { return }
            relay.cut(blocked: true)
            try await waitUntil { !guest.reconnections.isEmpty }
            guest.connect(host: "127.0.0.1", port: port)
            try await waitUntil { guest.connections.count == 1 && guest.reconnections.isEmpty }
            relay.unblock()
            try await expectNoMoreTries(relay)
            #expect(guest.connections.count == 1 && host.connections.count == 1)
            #expect(guest.lastError == nil && host.lastError == nil)
            group.cancelAll()
        }
    }

    @Test("A device that connects again replaces the connection that the host still thinks is open")
    func staleConnection() async throws {
        try await withThrowingTaskGroup { group in
            _ = try await connect(in: &group)
            guard case .ready(let port?) = host.hostingState else { return }
            let stale = try #require(host.connections.first)
            guest.connect(host: "127.0.0.1", port: port)
            try await waitUntil { host.connections.count == 1 && host.connections.first != stale }
            try await waitUntil { guest.connections.count == 1 }
            await host.send(.text("once"))
            try await waitUntil { guest.log.contains { $0.message.text == "once" } }
            #expect(host.log.count == 1 && guest.log.count == 1)
            #expect(host.events.map(\.kind) == [.connected, .reconnected])
            #expect(guest.events.map(\.kind) == [.connected, .connected])
            #expect(guest.lastError == nil && host.lastError == nil)
            group.cancelAll()
        }
    }
}
