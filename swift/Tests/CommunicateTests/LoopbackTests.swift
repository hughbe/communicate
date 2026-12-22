import Foundation
import Network
import Testing
@testable import Communicate

/// Sends messages over real TCP connections on this machine.
@Suite("Loopback", .timeLimit(.minutes(1)))
struct LoopbackTests {
    /// Echoes every message back with "echo" added to its metadata, then says goodbye.
    private func startEchoServer(in group: inout ThrowingTaskGroup<Void, any Error>) async throws -> UInt16 {
        try await startServer(name: "Echo", in: &group) { connection in
            for try await message in connection.messages {
                var echo = message
                echo.metadata["echo"] = "true"
                try await connection.send(echo)
            }
            await connection.close()
        }
    }

    @Test("Messages sent to a server come back intact, and the peer's name is known")
    func echo() async throws {
        try await withThrowingTaskGroup { group in
            let port = try await startEchoServer(in: &group)
            let connection = Connection(host: "127.0.0.1", port: port, localName: "Client")

            let large = Data((0..<1_000_000).map { UInt8(truncatingIfNeeded: $0) })
            let sent: [Message] = [.text("Hello"), .data(large, name: "large.bin"), try .json(["a": 1])]

            // Receive while sending, so neither side blocks on a full TCP buffer.
            let progress = Log<Double>()
            async let echoes: [Message] = {
                var received: [Message] = []
                for _ in sent {
                    received.append(try #require(await connection.receive { progress.append($0.fractionCompleted) }))
                }
                return received
            }()
            for message in sent {
                try await connection.send(message)
            }
            let received = try await echoes

            #expect(received.map(\.content) == sent.map(\.content))
            #expect(received.map(\.name) == sent.map(\.name))
            #expect(received.allSatisfy { $0.metadata["echo"] == "true" })
            #expect(progress.values.count >= 3)
            #expect(connection.peer?.name == "Echo")

            await connection.close()
            group.cancelAll()
        }
    }

    @Test("Messages sent from several tasks at once all arrive")
    func concurrentSends() async throws {
        try await withThrowingTaskGroup { group in
            let port = try await startEchoServer(in: &group)
            let connection = Connection(host: "127.0.0.1", port: port)

            async let names: Set<String> = {
                var names: Set<String> = []
                for _ in 0..<20 {
                    let message = try #require(await connection.receive())
                    #expect(message.content.count == 300_000 + Int(message.name!)!)
                    names.insert(message.name!)
                }
                return names
            }()
            try await withThrowingTaskGroup { senders in
                for index in 0..<20 {
                    senders.addTask {
                        try await connection.send(.data(Data(repeating: UInt8(index), count: 300_000 + index), name: "\(index)"))
                    }
                }
                try await senders.waitForAll()
            }
            #expect(try await names.count == 20)
            await connection.close()
            group.cancelAll()
        }
    }

    @Test("receive() returns nil after the other side says goodbye")
    func goodbye() async throws {
        try await withThrowingTaskGroup { group in
            let port = try await startEchoServer(in: &group)
            let connection = Connection(host: "127.0.0.1", port: port)
            try await connection.send(.text("ping"))
            #expect(try await connection.receive()?.text == "ping")

            await connection.close()
            #expect(try await connection.receive() == nil)
            #expect(try await connection.receive() == nil)
            group.cancelAll()
        }
    }

    @Test("A server that speaks another protocol is rejected")
    func wrongProtocol() async throws {
        try await withThrowingTaskGroup { group in
            let port = try await startRawServer(in: &group) { channel in
                try await channel.send(rawFrame(1, Data(#"{"name":"x","protocolName":"communicate","version":99}"#.utf8)))
                try await Task.sleep(for: .seconds(30))
            }
            let connection = Connection(host: "127.0.0.1", port: port)
            await #expect(throws: ProtocolError.unsupportedVersion(99)) {
                try await connection.receive()
            }
            group.cancelAll()
        }
    }

    @Test("A stream that ends without a goodbye is an error")
    func endWithoutGoodbye() async throws {
        try await withThrowingTaskGroup { group in
            let port = try await startRawServer(in: &group) { channel in
                let hello = rawFrame(1, Data(#"{"name":"x","protocolName":"communicate","version":2}"#.utf8))
                try await channel.send(hello, endOfStream: true)
                // Stay open, so the client sees a clean end of stream rather than a reset.
                try await Task.sleep(for: .seconds(30))
            }
            let connection = Connection(host: "127.0.0.1", port: port)
            await #expect(throws: ProtocolError.endedWithoutGoodbye) {
                try await connection.receive()
            }
            group.cancelAll()
        }
    }

    @Test("A handler's last messages arrive even when it returns straight after sending them")
    func flushBeforeReturning() async throws {
        let large = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0) })
        try await withThrowingTaskGroup { group in
            let port = try await startServer(in: &group) { connection in
                try await connection.send(.data(large, name: "large"))
                await connection.close()
            }
            let connection = Connection(host: "127.0.0.1", port: port)
            try await Task.sleep(for: .milliseconds(300))
            let message = try await connection.receive()
            #expect(message?.content == large)
            #expect(try await connection.receive() == nil)
            group.cancelAll()
        }
    }

    @Test("finish() returns after the timeout when the other side never closes")
    func finishTimeout() async throws {
        try await withThrowingTaskGroup { group in
            let port = try await startRawServer(in: &group) { channel in
                _ = try await readAll(channel)
                try await Task.sleep(for: .seconds(30))
            }
            let connection = Connection(host: "127.0.0.1", port: port)
            let start = ContinuousClock.now
            await connection.finish(timeout: .milliseconds(300))
            let elapsed = ContinuousClock.now - start
            #expect(elapsed >= .milliseconds(300))
            #expect(elapsed < .seconds(5))
            group.cancelAll()
        }
    }
}
