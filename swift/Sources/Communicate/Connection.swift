import Foundation
import Network
import Synchronization

/// A connection to another communicator that sends and receives ``Message`` values.
///
/// The connection opens and introduces itself as soon as it is created. When you have nothing
/// more to send, call ``close()``, keep receiving until ``receive(progress:)`` returns `nil`,
/// and then call ``finish(timeout:)``, so that everything you sent reaches the other side
/// before the connection is released. A ``Communicator/publish(advertise:txtRecord:port:onStateChange:handler:)``
/// handler only needs to return: the communicator finishes the connection for you.
///
/// ```swift
/// let connection = communicator.connect(to: peer)
/// try await connection.send(.text("Hello"))
/// await connection.close()
/// for try await message in connection.messages {
///     print(message.text ?? message.description)
/// }
/// await connection.finish()
/// ```
public final class Connection: Sendable, Identifiable, Hashable, CustomStringConvertible {
    /// The state of the underlying network connection.
    public typealias State = NetworkChannel<TCP>.State
    /// The state of a message that has started to arrive.
    public typealias Transfer = MessageAssembler.Transfer

    /// A value that identifies this connection for as long as the process runs.
    public let id = UUID()

    /// Changes to the connection's state. The stream finishes when the connection is
    /// cancelled or fails. It has one consumer.
    public let stateUpdates: AsyncStream<State>

    private let channel: NetworkConnection<TCP>
    private let introduction: Task<Void, any Error>
    private let nextMessageID = Mutex<UInt32>(1)
    private let closing = Mutex(ClosingState())
    private let receiving: Mutex<ReceiveState>

    private struct ReceiveState {
        var peer: WireProtocol.Hello?
        var assembler: MessageAssembler
    }

    /// Tracks the goodbye exchange. This side shuts down its sending half once it has both
    /// sent and received a goodbye, so the other side reading the end of the stream knows
    /// this side has read everything it sent.
    private struct ClosingState {
        var sentGoodbye = false
        var receivedGoodbye = false
        var sentEndOfStream = false

        /// Whether the end of the stream should be sent now. Returns `true` exactly once.
        mutating func shouldSendEndOfStream() -> Bool {
            guard sentGoodbye, receivedGoodbye, !sentEndOfStream else { return false }
            sentEndOfStream = true
            return true
        }
    }

    init(_ channel: NetworkConnection<TCP>, localName: String, maximumMessageSize: Int) {
        self.channel = channel
        receiving = Mutex(ReceiveState(assembler: MessageAssembler(maximumContentLength: maximumMessageSize)))
        let (stream, continuation) = AsyncStream.makeStream(of: State.self, bufferingPolicy: .bufferingNewest(8))
        stateUpdates = stream
        channel.onStateUpdate { _, state in
            continuation.yield(state)
            switch state {
            case .cancelled, .failed: continuation.finish()
            default: break
            }
        }
        // Sending the hello also opens the connection.
        introduction = Task {
            let hello = try WireProtocol.encodeHello(WireProtocol.Hello(name: localName))
            try await channel.send(WireProtocol.frame(.hello, hello))
        }
    }

    /// Creates a connection to a network endpoint.
    ///
    /// - Parameters:
    ///   - endpoint: Where to connect, such as a ``Peer/endpoint``.
    ///   - localName: The name the other side sees for this device.
    ///   - maximumMessageSize: The largest message content this side accepts, in bytes.
    public convenience init(
        to endpoint: NWEndpoint,
        localName: String = Communicator.defaultName,
        maximumMessageSize: Int = Communicator.defaultMaximumMessageSize
    ) {
        self.init(
            NetworkConnection(to: endpoint) { WireProtocol.stack() },
            localName: localName,
            maximumMessageSize: maximumMessageSize
        )
    }

    /// Creates a connection to a host name or IP address and port.
    public convenience init(
        host: String,
        port: UInt16,
        localName: String = Communicator.defaultName,
        maximumMessageSize: Int = Communicator.defaultMaximumMessageSize
    ) {
        let port = NWEndpoint.Port(rawValue: port) ?? .any
        self.init(
            to: .hostPort(host: NWEndpoint.Host(host), port: port),
            localName: localName,
            maximumMessageSize: maximumMessageSize
        )
    }

    /// The connection's current state.
    public var state: State {
        channel.state
    }

    /// The address of the other side, once the connection is open.
    public var remoteEndpoint: NWEndpoint? {
        channel.remoteEndpoint
    }

    /// How the other side introduced itself. `nil` until the first call to ``receive(progress:)``
    /// reads its hello.
    public var peer: WireProtocol.Hello? {
        receiving.withLock { $0.peer }
    }

    /// The other side's name if its hello has arrived, otherwise its address.
    public var description: String {
        peer?.name ?? remoteEndpoint.map { "\($0)" } ?? "Connection \(id.uuidString.prefix(8))"
    }

    // MARK: Sending

    /// Sends a message and waits until the network has accepted all of it.
    ///
    /// Several tasks can send at once. Their messages' chunks interleave, and the receiver
    /// puts each message back together.
    ///
    /// - Throws: ``ConnectionError/closed`` if ``close()`` was called before all of the message
    ///   was sent, or an `NWError` if the connection fails.
    public func send(_ message: Message) async throws {
        try checkOpenForSending()
        try await introduction.value
        let id = nextMessageID.withLock { id in
            defer { id &+= 1 }
            return id
        }
        let header = try WireProtocol.headerFrame(for: message, id: id)
        try await channel.send(WireProtocol.frame(.header, header))
        for chunk in WireProtocol.chunkFrames(for: message.content, id: id) {
            try Task.checkCancellation()
            try checkOpenForSending()
            try await channel.send(WireProtocol.frame(.chunk, chunk))
        }
    }

    /// The other side stops reading messages once it has this side's goodbye, so anything sent
    /// later would be lost without an error.
    private func checkOpenForSending() throws(ConnectionError) {
        if closing.withLock({ $0.sentGoodbye }) { throw .closed }
    }

    /// Tells the other side that this side has nothing more to send. The other side's
    /// ``receive(progress:)`` then returns `nil`.
    ///
    /// Wait for your sends to finish first. A message that is still being sent when the
    /// connection closes does not arrive. This side can keep receiving after it closes.
    /// Calling `close()` more than once has no further effect. Errors are ignored because the other side may already have gone.
    public func close() async {
        let isFirstCall = closing.withLock { state in
            defer { state.sentGoodbye = true }
            return !state.sentGoodbye
        }
        guard isFirstCall else { return }
        try? await introduction.value
        try? await channel.send(WireProtocol.frame(.goodbye, Data()))
        await sendEndOfStreamIfDone()
    }

    /// Shuts down this side's sending half once both sides have said goodbye.
    private func sendEndOfStreamIfDone() async {
        if closing.withLock({ $0.shouldSendEndOfStream() }) {
            try? await channel.send(Data(), endOfStream: true)
        }
    }

    /// Closes this side, then waits until the other side has said goodbye and ended its
    /// stream, or until `timeout` has passed.
    ///
    /// When it returns without timing out, the other side has read everything this side sent,
    /// so the connection can be released without losing data. Messages that arrive while it
    /// waits are discarded, so don't call it while another task is receiving.
    public func finish(timeout: Duration = .seconds(10)) async {
        await withTaskGroup { group in
            group.addTask {
                // Inside the time limit, because sending the goodbye waits for as long as the
                // other side isn't reading.
                await self.close()
                while (try? await self.receive()) != nil {}
                await self.readToEndOfStream()
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
            }
            await group.next()
            group.cancelAll()
        }
    }

    /// Reads and discards bytes until the other side ends its stream or the connection fails.
    private func readToEndOfStream() async {
        while let received = try? await channel.receive(atLeast: 1, atMost: 64 * 1024),
              !received.metadata.endOfStream {}
    }

    // MARK: Receiving

    /// Waits for the next complete message. Only one task may receive at a time, and the
    /// connection cannot be used after a receive is cancelled.
    ///
    /// - Parameter progress: Called each time more of a message's content arrives.
    /// - Returns: The message, or `nil` once the other side has said goodbye.
    /// - Throws: ``ProtocolError`` if the other side breaks the protocol, including when its
    ///   stream ends without a goodbye, or an `NWError` if the connection fails.
    public func receive(progress: (@Sendable (Transfer) -> Void)? = nil) async throws -> Message? {
        while true {
            if closing.withLock({ $0.receivedGoodbye }) { return nil }

            let (type, value) = try await readFrame()
            if type == .goodbye {
                closing.withLock { $0.receivedGoodbye = true }
                await sendEndOfStreamIfDone()
                return nil
            }

            let event = try receiving.withLock { state throws(ProtocolError) -> MessageAssembler.Event? in
                guard state.peer != nil else {
                    guard type == .hello else { throw .missingHello }
                    state.peer = try WireProtocol.decodeHello(value)
                    return nil
                }
                return try state.assembler.add(type: type, value: value)
            }

            switch event {
            case nil:
                continue
            case .progress(let transfer):
                progress?(transfer)
            case .message(let message):
                return message
            }
        }
    }

    /// Reads one frame: a one-byte type, a four-byte big-endian length, and the value.
    private func readFrame() async throws -> (WireProtocol.FrameType, Data) {
        let prefix = try await readExactly(WireProtocol.framePrefixLength)
        let rawType = Int(prefix[prefix.startIndex])
        let length = prefix.dropFirst().reduce(0) { $0 << 8 | Int($1) }
        guard let type = WireProtocol.FrameType(rawValue: rawType) else {
            throw ProtocolError.unknownFrameType(rawType)
        }
        let limit = type == .chunk ? WireProtocol.maximumChunkFrameSize : WireProtocol.maximumHeaderSize
        guard length <= limit else {
            throw ProtocolError.messageTooLarge
        }
        return (type, length == 0 ? Data() : try await readExactly(length))
    }

    private func readExactly(_ count: Int) async throws -> Data {
        let received = try await channel.receive(atLeast: count, atMost: count)
        guard received.content.count == count else {
            // A cancelled receive also returns less than was asked for.
            try Task.checkCancellation()
            throw ProtocolError.endedWithoutGoodbye
        }
        return received.content
    }

    /// The messages that arrive on this connection, ending when the other side says goodbye.
    public var messages: Messages {
        Messages(connection: self)
    }

    // MARK: Hashable

    public static func == (lhs: Connection, rhs: Connection) -> Bool {
        lhs.id == rhs.id
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

extension Connection {
    /// An asynchronous sequence of the messages that arrive on a connection.
    public struct Messages: AsyncSequence, Sendable {
        public typealias Element = Message

        let connection: Connection

        public func makeAsyncIterator() -> AsyncIterator {
            AsyncIterator(connection: connection)
        }

        public struct AsyncIterator: AsyncIteratorProtocol {
            let connection: Connection

            public mutating func next() async throws -> Message? {
                try await connection.receive()
            }
        }
    }
}

/// A connection was used in a way its state doesn't allow.
public enum ConnectionError: Error, Sendable, Equatable, LocalizedError {
    /// This side has already said goodbye, so it can't send any more messages.
    case closed

    public var errorDescription: String? {
        switch self {
        case .closed: "The connection is closed, so nothing more can be sent on it."
        }
    }
}
