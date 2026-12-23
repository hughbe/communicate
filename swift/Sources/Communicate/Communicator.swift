import Foundation
import Network

/// Accepts connections from other devices, finds other devices, and connects to them. All of them use the
/// same ``ServiceType``.
///
/// To accept connections, call ``host(advertise:txtRecord:port:onStateChange:onConnectionError:handler:)``
/// in a task. To find other devices, iterate ``browse()`` and pass a peer to ``connect(to:)``. Cancel
/// the task to stop.
///
/// ```swift
/// let communicator = Communicator(serviceType: "myapp", name: "Living Room")
///
/// // Host
/// try await communicator.host { connection in
///     for try await message in connection.messages {
///         try await connection.send(.text("Echo: \(message.text ?? "")"))
///     }
/// }
///
/// // Client
/// for try await peers in communicator.browse() {
///     guard let peer = peers.first else { continue }
///     let connection = communicator.connect(to: peer)
///     try await connection.send(.text("Hello"))
///     break
/// }
/// ```
public struct Communicator: Sendable {
    /// The Bonjour service type to advertise and browse for.
    public var serviceType: ServiceType
    /// The name other devices see, in Bonjour and on each connection.
    public var name: String
    /// The key that proves who this device is on each connection. Pass one from
    /// ``DeviceIdentity/stored(in:whileLocked:)`` if other devices should recognize this one next time the
    /// app runs.
    public var identity: DeviceIdentity
    /// The largest message content this side accepts, in bytes. A connection to a device that
    /// tries to send more fails with ``ProtocolError/messageTooLarge``.
    ///
    /// A message is held in memory until all of it has arrived, so set the limit to the largest
    /// message that your app needs.
    public var maximumMessageSize: Int

    /// The default for ``maximumMessageSize``, which is 256 MB.
    public static let defaultMaximumMessageSize = 256 << 20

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

    /// Whether a communicator that is hosting can accept connections.
    public enum HostingState: Sendable, Equatable {
        /// The listener is starting.
        case setup
        /// The listener is waiting for a usable network, for the given reason.
        case waiting(NWError)
        /// The listener is accepting connections on `port`.
        case ready(port: UInt16?)
        /// The listener stopped because of an error.
        case failed(NWError)
        /// Hosting was cancelled.
        case cancelled
    }

    /// Listens for connections, advertises this device with Bonjour under ``name``, and calls
    /// `handler` for every device that connects. Runs until the calling task is cancelled or the
    /// listener fails.
    ///
    /// Each connection stays open until its handler returns. The connection then says goodbye,
    /// if the handler did not, and waits up to ten seconds for the other side to close too,
    /// so that everything the handler sent arrives. An error thrown by a handler ends that
    /// connection only, and is passed to `onConnectionError`. To the other device it looks as if the
    /// connection dropped.
    ///
    /// - Parameters:
    ///   - advertise: Whether to advertise the service with Bonjour. Turn it off to accept
    ///     connections only from devices that know this device's address and `port`.
    ///   - txtRecord: Key-value pairs advertised alongside the service.
    ///   - port: The TCP port to listen on. Defaults to a port the system picks.
    ///   - onStateChange: Called when the listener's state changes.
    ///   - onConnectionError: Called when a connection ends because `handler` threw an error, or
    ///     because the other device didn't finish the handshake. The device is `nil` in the second
    ///     case. Nothing else reports these errors.
    ///   - handler: Handles one connection. ``Connection/device`` is already known when it is called.
    public func host(
        advertise: Bool = true,
        txtRecord: [String: String] = [:],
        port: UInt16? = nil,
        onStateChange: (@Sendable (HostingState) -> Void)? = nil,
        onConnectionError: (@Sendable (RemoteDevice?, any Error) -> Void)? = nil,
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
                onStateChange(HostingState(state, port: listener.port?.rawValue))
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
                try await connection.opened()
                try await handler(connection)
                await connection.finish()
            } catch {
                // An error in one connection's handler doesn't stop the listener.
                try Task.checkCancellation()
                onConnectionError?(connection.device, error)
            }
        }
    }

    // MARK: Finding devices

    /// The devices that are hosting on the local network now.
    ///
    /// The stream yields the full list, sorted by name, every time it changes. It runs until
    /// the consuming task is cancelled.
    public func browse() -> AsyncThrowingStream<[Peer], any Error> {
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

    /// Creates a connection to a peer found by ``browse()``.
    ///
    /// The connection starts to open straight away. You can send at once, and the message waits
    /// until the connection is ready.
    public func connect(to peer: Peer) -> Connection {
        Connection(to: peer.endpoint, localName: name, identity: identity, maximumMessageSize: maximumMessageSize)
    }

    /// Creates a connection to a host name or IP address and port, for devices that Bonjour
    /// can't find.
    public func connect(host: String, port: UInt16) -> Connection {
        Connection(host: host, port: port, localName: name, identity: identity, maximumMessageSize: maximumMessageSize)
    }
}

extension Communicator.HostingState {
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
