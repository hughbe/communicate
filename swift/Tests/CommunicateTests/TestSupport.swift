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
    handler: @escaping @Sendable (NetworkConnection<TCP>) async throws -> Void
) async throws -> UInt16 {
    let (ports, continuation) = AsyncStream.makeStream(of: UInt16.self)
    let listener = try NetworkListener(using: .parameters { TCP() })
    listener.onStateUpdate { listener, state in
        if state == .ready, let port = listener.port?.rawValue { continuation.yield(port) }
    }
    group.addTask { try await listener.run(handler) }
    for await port in ports { return port }
    throw CancellationError()
}

/// A communicator listening on a free port without Bonjour, through the same
/// ``Communicator/publish(advertise:txtRecord:port:onStateChange:handler:)`` code apps use.
func startServer(
    name: String = "Server",
    in group: inout ThrowingTaskGroup<Void, any Error>,
    handler: @escaping @Sendable (Connection) async throws -> Void
) async throws -> UInt16 {
    let (ports, continuation) = AsyncStream.makeStream(of: UInt16.self)
    let communicator = Communicator(serviceType: "test", name: name)
    group.addTask {
        try await communicator.publish(advertise: false, onStateChange: { state in
            if case .ready(let port?) = state { continuation.yield(port) }
        }, handler: handler)
    }
    for await port in ports { return port }
    throw CancellationError()
}

/// Reads everything a raw connection receives until the other side ends its stream. A
/// Communicate connection only ends its stream after both sides have said goodbye.
func readAll(_ channel: NetworkConnection<TCP>) async throws -> Data {
    var data = Data()
    while true {
        let received = try await channel.receive(atLeast: 1, atMost: 1 << 20)
        data.append(received.content)
        if received.metadata.endOfStream { return data }
    }
}

/// Collects values reported from other tasks.
final class Log<Value: Sendable>: Sendable {
    private let storage = Mutex<[Value]>([])
    func append(_ value: Value) { storage.withLock { $0.append(value) } }
    var values: [Value] { storage.withLock { $0 } }
}
