import CryptoKit
import Foundation
import Network
import Synchronization

/// A connection to another communicator that sends and receives ``Message`` values.
///
/// The connection opens as soon as it is created, and everything it sends is encrypted. Each side
/// proves its ``PublicIdentity`` to the other before any message is sent. Encryption doesn't tell
/// you whose device you reached, so pair the devices before you send anything private. The device
/// that connected calls ``pair(using:code:)``, and the other calls ``PairingHost/admit(_:)``.
///
/// When you have nothing more to send, call ``close()``, keep receiving until ``receive(progress:)`` returns `nil`,
/// and then call ``finish(timeout:)``, so that everything you sent reaches the other side
/// before the connection is released. A ``Communicator/host(advertise:txtRecord:port:onStateChange:onConnectionError:handler:)``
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

    /// What the handshake produced.
    private struct Session: Sendable {
        var device: RemoteDevice
        var binding: Data
        var writer: RecordWriter
    }

    /// A value that identifies this connection for as long as the process runs.
    public let id = UUID()

    /// Changes to the connection's state. The stream finishes when the connection is
    /// cancelled or fails. It has one consumer.
    public let stateUpdates: AsyncStream<State>

    /// Why the network can't reach the other device at the moment, each time that happens before the
    /// connection opens. It has one consumer.
    let unreachable: AsyncStream<NWError>
    /// Makes a new connection to the same place, or `nil` if the other device made this one.
    let redial: (@Sendable () -> Connection)?
    /// If this connection replaced one that dropped, the number of the try that made it and when it did.
    let reopened = Mutex<(attempt: Int, time: ContinuousClock.Instant)?>(nil)

    private let channel: NetworkConnection<TCP>
    private let opening: Task<Session, any Error>
    private let nextMessageID = Mutex<UInt32>(1)
    private let closing = Mutex(ClosingState())
    private let receiving: ReceivingState

    private struct ReceiveState {
        /// `nil` until the handshake is done.
        var device: RemoteDevice?
        var decoder: FrameDecoder?
        var assembler: MessageAssembler
        /// Whether the other side sent a pairing frame when this side expected messages.
        var receivedUnexpectedPairing = false
        /// Whether the other side has shut down its sending half.
        var reachedEndOfStream = false
    }

    /// Shares the state between the connection and the task that opens it.
    private final class ReceivingState: Sendable {
        let state: Mutex<ReceiveState>
        init(_ state: sending ReceiveState) { self.state = Mutex(state) }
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

    init(
        _ channel: NetworkConnection<TCP>,
        role: NoiseHandshake<NoiseP256>.Role,
        localName: String,
        identity: DeviceIdentity,
        maximumMessageSize: Int,
        ephemeral: P256.KeyAgreement.PrivateKey = .init(),
        kem: NoiseKEM = NoiseKEM(),
        redial: (@Sendable () -> Connection)? = nil
    ) {
        self.channel = channel
        self.redial = redial
        let receiving = ReceivingState(ReceiveState(assembler: MessageAssembler(maximumContentLength: maximumMessageSize)))
        self.receiving = receiving
        let (stream, continuation) = AsyncStream.makeStream(of: State.self, bufferingPolicy: .bufferingNewest(8))
        stateUpdates = stream
        let (unreachable, unreachableContinuation) = AsyncStream.makeStream(of: NWError.self, bufferingPolicy: .bufferingNewest(1))
        self.unreachable = unreachable
        channel.onStateUpdate { _, state in
            continuation.yield(state)
            switch state {
            case .waiting(let error):
                unreachableContinuation.yield(error)
            case .cancelled, .failed:
                continuation.finish()
                unreachableContinuation.finish()
            default: break
            }
        }
        // Sending the first frame also opens the connection.
        opening = Task {
            let (device, keys) = try await Self.shakeHands(on: channel, role: role, localName: localName, identity: identity, ephemeral: ephemeral, kem: kem)
            receiving.state.withLock {
                $0.device = device
                $0.decoder = FrameDecoder(cipher: keys.receiving)
            }
            return Session(device: device, binding: keys.binding, writer: RecordWriter(channel: channel, cipher: keys.sending))
        }
    }

    deinit {
        opening.cancel()
    }

    /// Creates a connection to a network endpoint.
    ///
    /// - Parameters:
    ///   - endpoint: Where to connect, such as a ``Peer/endpoint``.
    ///   - localName: The name the other side sees for this device.
    ///   - identity: The key that proves who this device is. The default is a new one, which the
    ///     other side can't recognize next time.
    ///   - maximumMessageSize: The largest message content this side accepts, in bytes.
    convenience init(
        to endpoint: NWEndpoint,
        localName: String = Communicator.defaultName,
        identity: DeviceIdentity = DeviceIdentity(),
        maximumMessageSize: Int = Communicator.defaultMaximumMessageSize
    ) {
        self.init(
            NetworkConnection(to: endpoint) { WireProtocol.stack() },
            role: .initiator,
            localName: localName,
            identity: identity,
            maximumMessageSize: maximumMessageSize,
            redial: {
                Connection(to: endpoint, localName: localName, identity: identity, maximumMessageSize: maximumMessageSize)
            }
        )
    }

    /// Creates a connection to a host name or IP address and port.
    convenience init(
        host: String,
        port: UInt16,
        localName: String = Communicator.defaultName,
        identity: DeviceIdentity = DeviceIdentity(),
        maximumMessageSize: Int = Communicator.defaultMaximumMessageSize
    ) {
        let port = NWEndpoint.Port(rawValue: port) ?? .any
        self.init(
            to: .hostPort(host: NWEndpoint.Host(host), port: port),
            localName: localName,
            identity: identity,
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

    /// The device at the other end, or `nil` until the handshake is done. ``opened()`` waits
    /// for it.
    public var device: RemoteDevice? {
        receiving.state.withLock { $0.device }
    }

    /// The other side's name once the handshake is done, otherwise its address.
    public var description: String {
        device?.name ?? remoteEndpoint.map { "\($0)" } ?? "Connection \(id.uuidString.prefix(8))"
    }

    // MARK: Opening

    /// Waits until the connection is encrypted, and returns the device at the other end.
    ///
    /// You don't have to call it before sending or receiving, which wait in the same way.
    ///
    /// - Throws: ``ProtocolError`` if the handshake fails, or an `NWError` if the connection does.
    @discardableResult
    public func opened() async throws -> RemoteDevice {
        try await opening.valueUnlessCancelled.device
    }

    /// Starts to check a code that the user copies from one device to the other. The exchange
    /// works only with the device at the other end of this connection.
    ///
    /// - Parameters:
    ///   - code: The code that this device shows, or that the user typed on it.
    ///   - role: Whether the user typed the code on this device or reads it from here.
    func codeExchange(code: String, role: CodeExchange.Role) async throws -> CodeExchange {
        try CodeExchange(code: code, role: role, binding: await opening.valueUnlessCancelled.binding)
    }

    /// Exchanges hellos, runs the handshake and returns the keys for the rest of the connection.
    private static func shakeHands(
        on channel: NetworkConnection<TCP>,
        role: NoiseHandshake<NoiseP256>.Role,
        localName: String,
        identity: DeviceIdentity,
        ephemeral: P256.KeyAgreement.PrivateKey,
        kem: NoiseKEM
    ) async throws -> (RemoteDevice, NoiseHandshake<NoiseP256>.Result) {
        let introduction = try WireProtocol.makeEncoder().encode(WireProtocol.Introduction(name: localName))
        let hello = WireProtocol.frame(.hello, try WireProtocol.makeEncoder().encode(WireProtocol.Hello()))
        var handshake = NoiseHandshake<NoiseP256>(role: role, identity: identity.key, prologue: WireProtocol.prologue, ephemeral: ephemeral, kem: kem)

        // Sending waits until the connection is open, which has no time limit of its own because
        // the network may not be available yet. The time limit starts after that.
        let greeting = switch role {
        case .initiator: hello + WireProtocol.frame(.handshake, try handshake.writeFirst())
        case .responder: hello
        }
        try await channel.sendFirst(greeting)

        return try await withTimeout(WireProtocol.handshakeTimeout) { [handshake] in
            var handshake = handshake
            guard case (.hello, let hello) = try await readFrame(from: channel) else { throw ProtocolError.missingHello }
            try WireProtocol.checkHello(hello)

            func readHandshake() async throws -> Data {
                guard case (.handshake, let message) = try await readFrame(from: channel) else { throw ProtocolError.malformedFrame }
                return message
            }
            let remoteIntroduction: Data
            switch role {
            case .initiator:
                remoteIntroduction = try handshake.readSecond(await readHandshake())
                try await channel.send(WireProtocol.frame(.handshake, try handshake.writeThird(payload: introduction)))
            case .responder:
                _ = try handshake.readFirst(await readHandshake())
                try await channel.send(WireProtocol.frame(.handshake, try handshake.writeSecond(payload: introduction)))
                remoteIntroduction = try handshake.readThird(await readHandshake())
            }
            guard let name = try? JSONDecoder().decode(WireProtocol.Introduction.self, from: remoteIntroduction).name,
                  let key = handshake.remoteIdentity else { throw ProtocolError.malformedFrame }
            return (RemoteDevice(name: name, identity: PublicIdentity(key: key)), handshake.finish())
        }
    }

    static func withTimeout<Value: Sendable>(
        _ timeout: Duration,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask(operation: operation)
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ProtocolError.handshakeTimedOut
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// Reads one frame that isn't encrypted.
    private static func readFrame(from channel: NetworkConnection<TCP>) async throws -> (WireProtocol.FrameType, Data) {
        let prefix = WireProtocol.FramePrefix(try await readExactly(WireProtocol.framePrefixLength, from: channel))!
        try prefix.check()
        return (prefix.type, prefix.length == 0 ? Data() : try await readExactly(prefix.length, from: channel))
    }

    private static func readExactly(_ count: Int, from channel: NetworkConnection<TCP>) async throws -> Data {
        let received = try await channel.receive(atLeast: count, atMost: count)
        guard received.content.count == count else {
            // A cancelled receive also returns less than was asked for.
            try Task.checkCancellation()
            throw ProtocolError.endedWithoutGoodbye
        }
        return received.content
    }

    // MARK: Sending

    /// Sends a message and waits until the network has accepted all of it.
    ///
    /// Several tasks can send at once. Their messages' chunks interleave, and the receiver
    /// puts each message back together.
    ///
    /// - Throws: ``ConnectionError/closed`` if ``close()`` was called before all of the message
    ///   was sent, ``ProtocolError`` if the handshake fails, or an `NWError` if the connection
    ///   does.
    public func send(_ message: Message) async throws {
        try checkOpenForSending()
        let writer = try await opening.valueUnlessCancelled.writer
        let id = nextMessageID.withLock { id in
            defer { id &+= 1 }
            return id
        }
        let header = try WireProtocol.headerFrame(for: message, id: id)
        try await writer.send(WireProtocol.frame(.header, header))
        for chunk in WireProtocol.chunkFrames(for: message.content, id: id) {
            try Task.checkCancellation()
            try checkOpenForSending()
            try await writer.send(WireProtocol.frame(.chunk, chunk))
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
        guard let writer = try? await opening.valueUnlessCancelled.writer else { return }
        try? await writer.send(WireProtocol.frame(.goodbye, Data()))
        await sendEndOfStreamIfDone(writer)
    }

    /// Shuts down this side's sending half once both sides have said goodbye.
    private func sendEndOfStreamIfDone(_ writer: RecordWriter) async {
        if closing.withLock({ $0.shouldSendEndOfStream() }) {
            try? await writer.send(Data(), endOfStream: true)
        }
    }

    /// Closes this side, then waits until the other side has said goodbye and ended its
    /// stream, or until `timeout` has passed.
    ///
    /// Messages that arrive while it waits are discarded, so don't call it while another task is
    /// receiving.
    ///
    /// - Returns: Whether the other side read everything this side sent. It is `false` if the time ran
    ///   out, the connection failed, or the other device pairs and this one didn't.
    @discardableResult
    public func finish(timeout: Duration = .seconds(10)) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                // Inside the time limit, because sending the goodbye waits for as long as the
                // other side isn't reading.
                await self.close()
                while (try? await self.receive()) != nil {}
                let isAtEnd = await self.readToEndOfStream()
                // The other side ends its stream only after it has read this side's goodbye.
                return isAtEnd && self.closing.withLock { $0.receivedGoodbye }
                    && !self.receiving.state.withLock { $0.receivedUnexpectedPairing }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            return await group.next() ?? false
        }
    }

    /// Reads and discards bytes until the other side ends its stream or the connection fails.
    /// Returns whether the stream ended.
    private func readToEndOfStream() async -> Bool {
        while !receiving.state.withLock({ $0.reachedEndOfStream }) {
            guard let received = try? await channel.receive(atLeast: 1, atMost: 64 * 1024) else { return false }
            if received.metadata.endOfStream { return true }
            // A cancelled receive returns nothing.
            if received.content.isEmpty { return false }
        }
        return true
    }

    // MARK: Receiving

    /// Waits for the next complete message. Only one task may receive at a time, and the
    /// connection cannot be used after a receive is cancelled.
    ///
    /// - Parameter progress: Called each time more of a message's content arrives, and when all of it has.
    /// - Returns: The message, or `nil` once the other side has said goodbye.
    /// - Throws: ``ProtocolError`` if the other side breaks the protocol, including when its
    ///   stream ends without a goodbye, or an `NWError` if the connection fails.
    public func receive(progress: (@Sendable (Transfer) -> Void)? = nil) async throws -> Message? {
        let writer = try await opening.valueUnlessCancelled.writer
        while true {
            guard let (type, value) = try await readFrameUntilGoodbye(writer) else { return nil }
            if type == .pairing {
                receiving.state.withLock { $0.receivedUnexpectedPairing = true }
                if case .request = try? JSONDecoder().decode(PairingMessage.self, from: value) {
                    try? await sendPairing(.refused(.notPaired))
                }
                throw ProtocolError.unexpectedPairing
            }

            let (message, transfer) = try receiving.state.withLock { state throws(ProtocolError) in
                try state.assembler.add(type: type, value: value)
            }
            progress?(transfer)
            if let message { return message }
        }
    }

    /// Reads the next frame, or returns `nil` once the other side has said goodbye.
    private func readFrameUntilGoodbye(_ writer: RecordWriter) async throws -> (WireProtocol.FrameType, Data)? {
        if closing.withLock({ $0.receivedGoodbye }) { return nil }
        let frame = try await readFrame()
        guard frame.0 == .goodbye else { return frame }
        closing.withLock { $0.receivedGoodbye = true }
        await sendEndOfStreamIfDone(writer)
        return nil
    }

    /// Reads and decrypts until a whole frame has arrived.
    private func readFrame() async throws -> (WireProtocol.FrameType, Data) {
        while true {
            let frame = try receiving.state.withLock { state throws(ProtocolError) in try state.decoder?.next() }
            if let frame { return frame }

            let received = try await channel.receive(atLeast: 1, atMost: 256 * 1024)
            guard !received.content.isEmpty else {
                // A cancelled receive also returns nothing.
                try Task.checkCancellation()
                throw ProtocolError.endedWithoutGoodbye
            }
            receiving.state.withLock {
                $0.decoder?.add(received.content)
                $0.reachedEndOfStream = received.metadata.endOfStream
            }
        }
    }

    // MARK: Pairing

    func sendPairing(_ message: PairingMessage) async throws {
        try checkOpenForSending()
        let writer = try await opening.valueUnlessCancelled.writer
        try await writer.send(WireProtocol.frame(.pairing, try WireProtocol.makeEncoder().encode(message)))
    }

    /// Waits for the next pairing frame.
    ///
    /// - Throws: The reason if the other side refused to pair, ``PairingError/stopped`` if it said
    ///   goodbye, or ``PairingError/notPaired`` if it sent a message instead.
    func receivePairing() async throws -> PairingMessage {
        let writer = try await opening.valueUnlessCancelled.writer
        guard let (type, value) = try await readFrameUntilGoodbye(writer) else { throw PairingError.stopped }
        switch type {
        case .pairing: break
        case .header, .chunk: throw PairingError.notPaired
        default: throw ProtocolError.malformedFrame
        }
        guard let message = try? JSONDecoder().decode(PairingMessage.self, from: value) else { throw ProtocolError.malformedFrame }
        if case .refused(let refusal) = message { throw refusal.error }
        return message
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

extension NetworkConnection<TCP> {
    /// Sends the first bytes on a connection, which also starts it.
    ///
    /// The Network framework starts a connection in the background. If the send is cancelled before
    /// that has happened, the send may never return, and if nothing else keeps the connection, the
    /// framework may stop the app with "Neither nw nor nwGroup is initialized". This method keeps
    /// the connection and passes the cancellation on only once the connection has started.
    func sendFirst(_ content: Data) async throws {
        let sending = Task { try await self.send(content) }
        try await withTaskCancellationHandler {
            try await sending.value
        } onCancel: {
            Task.detached {
                while self.state == .setup { try? await Task.sleep(for: .milliseconds(5)) }
                sending.cancel()
            }
        }
    }
}
