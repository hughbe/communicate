import Foundation
import Network
import Synchronization
import Testing
@testable import Communicate
@testable import CommunicateUI

/// Checks that connections behave when the other device misbehaves, stalls or disappears.
@Suite("Robustness", .timeLimit(.minutes(1)))
struct RobustnessTests {
    @Test("A message in many small chunks is put together without copying it for every chunk")
    func manyChunks() throws {
        var assembler = MessageAssembler()
        let header = try JSONSerialization.data(withJSONObject: ["id": 1, "contentType": "public.data", "length": 32 << 20])
        _ = try assembler.add(type: .header, value: header)
        let chunk = Data([0, 0, 0, 1]) + Data(repeating: 7, count: 1024)
        let start = ContinuousClock.now
        var message: Message?
        for _ in 0..<(32 << 10) {
            message = try assembler.add(type: .chunk, value: chunk).message
        }
        #expect(message?.content.count == 32 << 20)
        // Copying each time would move 500 GB, which takes minutes.
        #expect(ContinuousClock.now - start < .seconds(15))
    }

    @Test("Content types that aren't valid identifiers are accepted", arguments: ["", " ", "/", "é", "text/plain"])
    func oddContentTypes(type: String) throws {
        var assembler = MessageAssembler()
        let header = try JSONSerialization.data(withJSONObject: ["id": 1, "contentType": type, "length": 0])
        guard try assembler.add(type: .header, value: header).message != nil else {
            Issue.record("An empty message is complete after its header.")
            return
        }
    }

    @Test("finish(timeout:) returns on time when the other side has stopped reading")
    func stalledPeer() async throws {
        try await withThrowingTaskGroup { group in
            let port = try await startRawServer(in: &group) { _ in
                try await Task.sleep(for: .seconds(30))
            }
            let connection = Connection(host: "127.0.0.1", port: port)
            // Far more than the TCP buffers hold, so sending blocks.
            let sending = Task { try await connection.send(.data(Data(count: 64 << 20))) }
            try await Task.sleep(for: .milliseconds(500))
            let start = ContinuousClock.now
            #expect(await connection.finish(timeout: .seconds(1)) == false)
            #expect(ContinuousClock.now - start < .seconds(5))
            sending.cancel()
            _ = await sending.result
            group.cancelAll()
        }
    }

    @Test("A cancelled receive throws CancellationError")
    func cancelledReceive() async throws {
        try await withThrowingTaskGroup { group in
            let port = try await startServer(in: &group) { connection in
                while try await connection.receive() != nil {}
            }
            let connection = Connection(host: "127.0.0.1", port: port)
            try await connection.send(.text("Hello"))
            let receiving = Task { try await connection.receive() }
            try await Task.sleep(for: .milliseconds(200))
            receiving.cancel()
            await #expect(throws: CancellationError.self) { try await receiving.value }
            group.cancelAll()
        }
    }

    @Test("Sending after close throws instead of losing the message")
    func sendAfterClose() async throws {
        try await withThrowingTaskGroup { group in
            let port = try await startServer(in: &group) { connection in
                while try await connection.receive() != nil {}
            }
            let connection = Connection(host: "127.0.0.1", port: port)
            await connection.close()
            await #expect(throws: ConnectionError.closed) { try await connection.send(.text("Too late")) }
            group.cancelAll()
        }
    }

    @Test("Messages over 256 MB are refused unless the app allows them")
    func defaultLimit() throws {
        func header(_ length: Int) -> Data { Data(#"{"contentType":"public.data","id":1,"length":\#(length)}"#.utf8) }
        var normal = MessageAssembler()
        _ = try normal.add(type: .header, value: header(256 << 20))
        var strict = MessageAssembler()
        #expect(throws: ProtocolError.messageTooLarge) { try strict.add(type: .header, value: header(256 << 20 + 1)) }
        var generous = MessageAssembler(maximumContentLength: 1 << 40)
        _ = try generous.add(type: .header, value: header(1 << 39))
    }

    @Test("A connection refuses messages larger than its limit")
    func maximumMessageSize() async throws {
        try await withThrowingTaskGroup { group in
            let port = try await startServer(in: &group) { connection in
                try await connection.send(.data(Data(count: 1000)))
                try await connection.send(.data(Data(count: 1001)))
            }
            let connection = Connection(host: "127.0.0.1", port: port, maximumMessageSize: 1000)
            #expect(try await connection.receive()?.content.count == 1000)
            await #expect(throws: ProtocolError.messageTooLarge) { try await connection.receive() }
            group.cancelAll()
        }
    }
}

/// Runs two sessions against each other over Bonjour on this machine.
@Suite("Abandoned connections", .timeLimit(.minutes(1)))
struct AbandonedConnectionTests {
    @Test("A connection that is given up before it starts doesn't get stuck")
    func cancelledBeforeStarting() async throws {
        var stuck = 0
        for _ in 0..<300 {
            // Nothing answers at this address, so the send can end only by being cancelled.
            let channel = Channel(to: .hostPort(host: "127.0.0.2", port: 9))
            let (ended, continuation) = AsyncStream.makeStream(of: Bool.self)
            let sending = Task {
                try? await channel.send(Data([1]))
                continuation.yield(true)
            }
            sending.cancel()
            let limit = Task {
                try await Task.sleep(for: .seconds(1))
                continuation.yield(false)
            }
            for await returned in ended {
                if !returned { stuck += 1 }
                break
            }
            limit.cancel()
            // A few are enough to know, and each one takes a second.
            if stuck == 3 { break }
        }
        #expect(stuck == 0)
    }

    @Test("A connection tries again if its local port is in use")
    func localPortInUse() async throws {
        try await withThrowingTaskGroup { group in
            let port = try await startRawServer(in: &group) { channel in
                try await channel.send(try await channel.receive(exactly: 1).content)
            }
            // Take a port, so that connecting from it fails until it is free.
            let holder = socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    #expect(bind(holder, $0, length) == 0 && getsockname(holder, $0, &length) == 0)
                }
            }
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .init(rawValue: UInt16(bigEndian: address.sin_port))!)
            let channel = Channel(to: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!), using: parameters)
            let states = Log<Channel.State>()
            channel.onStateChange { states.append($0) }
            async let echo = {
                try await channel.send(Data([7]))
                return try await channel.receive(exactly: 1).content
            }()
            try await Task.sleep(for: .milliseconds(350))
            #expect(!states.values.contains(.ready))
            close(holder)
            #expect(try await echo == Data([7]))
            #expect(!states.values.contains { if case .waiting = $0 { true } else { false } })
            group.cancelAll()
        }
    }

    /// With `NetworkConnection` instead of ``Channel``, this stops the test run instead of failing.
    @Test("Using a connection after it was cancelled doesn't crash", arguments: [true, false])
    func usedAfterCancelling(cancelsFirst: Bool) async throws {
        let ends = Atomic(0)
        // More would find a crash more often, but the system keeps the port of each one for 30 seconds.
        let count = 800
        try await withThrowingTaskGroup { group in
            let port = try await startRawServer(in: &group) { channel in
                defer { ends.add(1, ordering: .relaxed) }
                while try await !channel.receive(atLeast: 1, atMost: 100).content.isEmpty {
                    try await channel.send(Data([2]))
                }
            }
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<4 {
                    group.addTask {
                        for _ in 0..<count / 4 {
                            let channel = Channel(to: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!))
                            try? await channel.send(Data([1]))
                            _ = try? await channel.receive(atLeast: 1, atMost: 1)
                            let receiving = Task { _ = try? await channel.receive(atLeast: 1, atMost: 100) }
                            if !cancelsFirst { try? await Task.sleep(for: .milliseconds(2)) }
                            receiving.cancel()
                            await receiving.value
                            // The connection is closed, so these end at once even though nothing cancels them.
                            await #expect(throws: (any Error).self) { try await channel.send(Data([3])) }
                            await #expect(throws: (any Error).self) { try await channel.receive(atLeast: 1, atMost: 100) }
                        }
                    }
                }
            }
            // The other side sees each one close.
            let limit = ContinuousClock.now + .seconds(5)
            while ends.load(ordering: .relaxed) < count, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
            group.cancelAll()
        }
        #expect(ends.load(ordering: .relaxed) == count)
    }
}

@MainActor
@Suite("Session", .serialized, .timeLimit(.minutes(1)))
struct SessionTests {
    private func eventually(_ what: Comment, _ condition: () -> Bool) async {
        for _ in 0..<500 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        Issue.record(what)
    }

    @Test("A session leaves itself out of the peers, even when Bonjour lists it without its details")
    func ownPeer() {
        let session = CommunicationSession(serviceType: "test", name: "Me")
        func peer(_ name: String, session: String?) -> Peer {
            Peer(
                name: name,
                serviceType: "_test._tcp",
                domain: "local.",
                txtRecord: session.map { ["session": $0] } ?? [:],
                endpoint: .hostPort(host: "127.0.0.1", port: 1)
            )
        }
        let other = peer("Other", session: "another session")
        let plain = peer("PC", session: nil)
        #expect(session.others(in: [other, plain, peer("Me", session: session.sessionID)]) == [other, plain])
        #expect(session.others(in: [plain, peer("Me", session: nil)]) == [plain])
        // Another device can use the name later.
        let namesake = peer("Me", session: "another session")
        #expect(session.others(in: [namesake]) == [namesake])
        #expect(session.others(in: [peer("Me", session: nil)]).count == 1)
    }

    @Test("Sessions find each other, exchange messages and disconnect without errors")
    func conversation() async throws {
        let type = ServiceType("cmt\(UInt16.random(in: 1000...9999))")
        let host = CommunicationSession(serviceType: type, name: "Host")
        let guest = CommunicationSession(serviceType: type, name: "Guest")
        host.startHosting()
        // Stopping and starting again straight away must leave the session hosting.
        host.stopHosting()
        host.startHosting()
        guest.startBrowsing()
        await eventually("The guest never found the host.") { !guest.peers.isEmpty }
        #expect(host.isHosting)
        // A session that hosts and browses finds the others and not itself.
        host.startBrowsing()
        guest.startHosting()
        await eventually("The host never found the guest.") { !host.peers.isEmpty }
        try await Task.sleep(for: .milliseconds(500))
        #expect(host.peers.map(\.name) == ["Guest"])
        #expect(guest.peers.map(\.name) == ["Host"])
        guest.stopHosting()
        if case .ready = host.hostingState {} else { Issue.record("Hosting state is \(String(describing: host.hostingState)).") }

        await guest.send(.text("Too early"))
        #expect(guest.lastError == "The message wasn’t sent, because no device is connected." && guest.log.isEmpty)
        guest.lastError = nil

        let connection = guest.connect(to: try #require(guest.peers.first))
        await guest.send(.text("Hello"), to: connection)
        #expect(guest.log.first?.device.name == "Host")
        await eventually("The message never arrived.") { host.log.first?.message.text == "Hello" }
        await host.send(.text("Hi"))
        await eventually("The reply never arrived.") { guest.log.contains { $0.message.text == "Hi" } }
        #expect(host.log.map(\.device.name) == ["Guest", "Guest"])

        // The device that accepted the connection can end it too.
        host.disconnect(try #require(host.connections.first))
        await eventually("The connections never closed.") { host.connections.isEmpty && guest.connections.isEmpty }
        host.stop()
        guest.stop()
        try await Task.sleep(for: .milliseconds(300))
        #expect(!host.isHosting && host.hostingState == nil)
        #expect(!guest.isBrowsing && guest.peers.isEmpty)
        #expect(host.lastError == nil)
        #expect(guest.lastError == nil)
    }

    @Test("Stopping hosting closes accepted connections without reporting an error on the host")
    func stopWhileConnected() async throws {
        let type = ServiceType("cmt\(UInt16.random(in: 1000...9999))")
        let host = CommunicationSession(serviceType: type, name: "Host")
        let guest = CommunicationSession(serviceType: type, name: "Guest")
        host.startHosting()
        guest.startBrowsing()
        await eventually("The guest never found the host.") { !guest.peers.isEmpty }
        let connection = guest.connect(to: try #require(guest.peers.first))
        await guest.send(.text("Hello"), to: connection)
        await eventually("The message never arrived.") { !host.log.isEmpty }
        host.stopHosting()
        await eventually("The host kept the connection.") { host.connections.isEmpty }
        await eventually("The guest kept the connection.") { guest.connections.isEmpty }
        #expect(host.lastError == nil)
        guest.stop()
    }
}
