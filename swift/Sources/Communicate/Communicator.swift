import Foundation
import Network

/// Publishes, finds and connects to other communicators that share a ``ServiceType``.
///
/// To accept connections, call ``publish(advertise:txtRecord:port:onStateChange:handler:)`` in a
/// task. To find other communicators, iterate ``peers()`` and pass a peer to
/// ``connect(to:)``. Cancel the task to stop.
///
/// ```swift
/// let communicator = Communicator(serviceType: "myapp", name: "Living Room")
///
/// // Host
/// try await communicator.publish { connection in
///     for try await message in connection.messages {
///         try await connection.send(.text("Echo: \(message.text ?? "")"))
///     }
/// }
///
/// // Client
/// for try await peers in communicator.peers() {
///     guard let peer = peers.first else { continue }
///     let connection = communicator.connect(to: peer)
///     try await connection.send(.text("Hello"))
///     break
/// }
/// ```
public struct Communicator: Sendable {
    /// The Bonjour service type to publish and browse for.
    public var serviceType: ServiceType
    /// The name other devices see, in Bonjour and on each connection.
    public var name: String
    /// The key that proves who this device is on each connection. Pass one from
    /// ``DeviceIdentity/stored(in:)`` if other devices should recognize this one next time the
    /// app runs.
    public var identity: DeviceIdentity
    /// The largest message content this side accepts, in bytes. A connection to a device that
    /// tries to send more fails with ``ProtocolError/messageTooLarge``.
    ///
    /// A message is held in memory until all of it has arrived. Set a limit that suits your
    /// app if it accepts connections from devices you don't trust.
    public var maximumMessageSize: Int

    /// The default for ``maximumMessageSize``: 4 GiB.
    public static let defaultMaximumMessageSize = 4 << 30

    /// Creates a communicator.
    ///
    /// - Parameters:
    ///   - serviceType: The Bonjour service type. Every device that should find this one
    ///     must use the same type.
    ///   - name: The name other devices see. Defaults to this computer's network name.
    ///   - identity: The key that proves who this device is. The default is a new one, which
    ///     other devices can't recognize after the app quits.
    ///   - maximumMessageSize: The largest message content this side accepts, in bytes.
    public init(
        serviceType: ServiceType,
        name: String = Communicator.defaultName,
        identity: DeviceIdentity = DeviceIdentity(),
        maximumMessageSize: Int = Communicator.defaultMaximumMessageSize
    ) {
        self.serviceType = serviceType
        self.name = name
        self.identity = identity
        self.maximumMessageSize = maximumMessageSize
    }

    /// This computer's network name, without the `.local` suffix.
    public static var defaultName: String {
        let hostName = ProcessInfo.processInfo.hostName
        return hostName.hasSuffix(".local") ? String(hostName.dropLast(6)) : hostName
    }

    // MARK: Hosting

    /// The state of a published listener.
    public enum ListenerState: Sendable, Equatable {
        case setup
        /// The listener is waiting for a usable network, for the given reason.
        case waiting(NWError)
        /// The listener is published and accepting connections on `port`.
        case ready(port: UInt16?)
        case failed(NWError)
        case cancelled
    }

    /// Listens for connections, publishes this communicator with Bonjour under ``name``, and
    /// calls `handler` for every connection that arrives. Runs until the calling task is
    /// cancelled or the listener fails.
    ///
    /// Each connection stays open until its handler returns. The connection then says goodbye,
    /// if the handler did not, and waits up to ten seconds for the other side to close too,
    /// so that everything the handler sent arrives. An error thrown by a handler closes that
    /// connection only.
    ///
    /// - Parameters:
    ///   - advertise: Whether to publish the service with Bonjour. Turn it off to accept
    ///     connections only from devices that know this device's address and `port`.
    ///   - txtRecord: Key-value pairs published alongside the service.
    ///   - port: The TCP port to listen on. Defaults to a port the system picks.
    ///   - onStateChange: Called when the listener's state changes.
    ///   - handler: Called for every new connection.
    public func publish(
        advertise: Bool = true,
        txtRecord: [String: String] = [:],
        port: UInt16? = nil,
        onStateChange: (@Sendable (ListenerState) -> Void)? = nil,
        handler: @escaping @Sendable (Connection) async throws -> Void
    ) async throws {
        var parameters = NWParametersBuilder<TCP>.parameters { WireProtocol.stack() }
        if let port, let localPort = NWEndpoint.Port(rawValue: port) {
            parameters = parameters.localPort(localPort)
        }
        let provider = BonjourListenerProvider.bonjour(
            name: name,
            type: serviceType.bonjourType,
            domain: serviceType.domain,
            txtRecord: txtRecord.isEmpty ? nil : NWTXTRecord(txtRecord)
        )
        let listener = advertise
            ? try NetworkListener(for: provider, using: parameters)
            : try NetworkListener(using: parameters)
        if let onStateChange {
            listener.onStateUpdate { listener, state in
                onStateChange(ListenerState(state, port: listener.port?.rawValue))
            }
        }
        try await listener.run { channel in
            let connection = Connection(
                channel,
                role: .responder,
                localName: name,
                identity: identity,
                maximumMessageSize: maximumMessageSize
            )
            do {
                try await handler(connection)
                await connection.finish()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // An error in one connection's handler does not stop the listener.
            }
        }
    }

    // MARK: Finding peers

    /// The communicators currently published on the local network.
    ///
    /// The stream yields the full list, sorted by name, every time it changes. It runs until
    /// the consuming task is cancelled.
    public func peers() -> AsyncThrowingStream<[Peer], any Error> {
        let browser = NetworkBrowser(
            for: .bonjour(serviceType.bonjourType, domain: serviceType.domain, includeTxtRecord: true)
        )
        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                do {
                    try await browser.run { endpoints in
                        let peers = endpoints.map(Peer.init).sorted {
                            $0.name.localizedStandardCompare($1.name) == .orderedAscending
                        }
                        continuation.yield(peers)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Connecting

    /// Creates a connection to a peer found by ``peers()``.
    ///
    /// The connection starts to open straight away. You can send at once, and the message waits
    /// until the connection is ready.
    public func connect(to peer: Peer) -> Connection {
        Connection(to: peer.endpoint, localName: name, identity: identity, maximumMessageSize: maximumMessageSize)
    }

    /// Creates a connection to a host name or IP address and port, for peers that Bonjour
    /// cannot see.
    public func connect(host: String, port: UInt16) -> Connection {
        Connection(host: host, port: port, localName: name, identity: identity, maximumMessageSize: maximumMessageSize)
    }
}

extension Communicator.ListenerState {
    init(_ state: NetworkListener<TCP>.State, port: UInt16?) {
        switch state {
        case .setup: self = .setup
        case .waiting(let error): self = .waiting(error)
        case .ready: self = .ready(port: port)
        case .failed(let error): self = .failed(error)
        case .cancelled: self = .cancelled
        @unknown default: self = .setup
        }
    }
}
