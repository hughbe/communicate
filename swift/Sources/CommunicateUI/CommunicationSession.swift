import Communicate
import Foundation
import Observation

/// Observable state for a SwiftUI app that hosts, finds and talks to other communicators.
///
/// Create one session per service type and keep it in the environment or in `@State`.
/// Everything it publishes changes on the main actor.
///
/// ```swift
/// @State private var session = CommunicationSession(serviceType: "myapp")
///
/// var body: some View {
///     PeerList(session: session)
///         .task { session.startBrowsing() }
/// }
/// ```
///
/// Give the session ``trustedDevices`` to connect only to devices that the user has paired. Then add
/// ``SwiftUICore/View/pairing(for:)`` to a view, which shows the codes and asks for them.
@Observable
@MainActor
public final class CommunicationSession {
    /// A message together with the connection it arrived on or was sent to.
    public struct Entry: Identifiable, Sendable {
        /// Whether this device received or sent the message.
        public enum Direction: Sendable {
            case received
            case sent
        }

        public let id = UUID()
        /// When the message was sent, or when it finished arriving.
        public let date: Date
        public let direction: Direction
        /// The connection the message travelled on.
        public let connectionID: Connection.ID
        public let message: Message
    }

    /// Something that happened to a connection, for showing to the user.
    public struct Event: Identifiable, Sendable {
        public enum Kind: Sendable {
            /// The devices connected, and paired if the session needs that.
            case connected
            /// The user disconnected on this device.
            case disconnected
            /// The other device disconnected on purpose.
            case disconnectedByOtherDevice
            /// The connection was cut off. If this device made it, the session may connect again.
            case dropped
            /// The devices connected again after a drop.
            case reconnected
        }

        public let id = UUID()
        public let date: Date
        public let kind: Kind
        public let device: Connection.RemoteDevice
    }

    /// A device that the session is trying to connect to again after the connection dropped.
    public struct Reconnection: Identifiable, Sendable {
        /// The ID of the connection that dropped.
        public let id: Connection.ID
        /// The device that the connection was to.
        public let device: Connection.RemoteDevice
        /// The number of the current try, starting from 1.
        public fileprivate(set) var attempt = 1
    }

    /// The communicator the session uses to host, browse and connect.
    public let communicator: Communicator

    /// The communicators found on the local network while browsing, apart from this session.
    public private(set) var peers: [Peer] = []
    /// The open connections, both those this device made and those it accepted. If the session
    /// has ``trustedDevices``, a connection appears once its device has paired.
    public private(set) var connections: [Connection] = []
    /// The connections that this device is making and that haven't paired yet. They move to
    /// ``connections`` once they have. Always empty without ``trustedDevices``.
    public private(set) var pendingConnections: [Connection] = []
    /// The devices that the session is connecting to again. Each leaves the list when it is back in
    /// ``connections``, with a new `Connection`, or when the session gives up.
    public private(set) var reconnections: [Reconnection] = []
    /// Every message sent or received, oldest first.
    public private(set) var log: [Entry] = []
    /// When devices connected and disconnected, oldest first.
    public private(set) var events: [Event] = []
    /// The state of the listener while hosting, or `nil` when not hosting.
    public private(set) var hostingState: Communicator.ListenerState?
    /// The messages that have started to arrive but are not complete, by connection.
    public private(set) var transfers: [Connection.ID: Connection.Transfer] = [:]
    /// The most recent error, for showing to the user.
    public var lastError: String?

    /// The devices that can connect without a code, or `nil` if the session connects to any device.
    public let trustedDevices: TrustedDevices?
    /// How often to try again when a connection that this device made drops, or `nil` to not connect
    /// again. It isn't used after either device disconnects on purpose.
    public var reconnectionPolicy: ReconnectionPolicy? = ReconnectionPolicy()
    /// Shows codes to devices that connect to this one. `nil` without ``trustedDevices``.
    public let pairingHost: PairingHost?
    /// Asks for the codes of devices that this one connects to.
    public let pairingPrompt = PairingPrompt()

    /// Whether the session is publishing this device for others to connect to.
    public var isHosting: Bool { hostingTask != nil }
    /// Whether the session is looking for other devices.
    public var isBrowsing: Bool { browsingTask != nil }

    /// The TXT record key and value that tell this session apart from the others on the network.
    /// Its name doesn't, because Bonjour renames a device when two have the same name.
    private static let sessionKey = "session"
    let sessionID = UUID().uuidString
    private var ownPeerIDs: Set<Peer.ID> = []

    private var hostingTask: Task<Void, Never>?
    private var browsingTask: Task<Void, Never>?
    /// Counts calls to start and stop, so that a task that was stopped can't change the state of
    /// one that started after it.
    private var hostingRun = 0
    private var browsingRun = 0
    private var connectionTasks: [Connection.ID: Task<Void, Never>] = [:]
    /// The connections that other devices made.
    private var acceptedConnections: Set<Connection.ID> = []
    /// The connections that this device said goodbye on. It doesn't matter how they end.
    private var closingConnections: Set<Connection.ID> = []

    /// Creates a session.
    ///
    /// - Parameters:
    ///   - serviceType: The Bonjour service type to publish and browse for.
    ///   - name: The name other devices see. Defaults to this computer's network name.
    ///   - identity: The key that proves who this device is. The default is a new one, which
    ///     other devices can't recognize after the app quits.
    ///   - trustedDevices: The devices that can connect without a code. If it is `nil`, the session
    ///     connects to any device and never pairs. Both devices must do the same.
    public init(
        serviceType: ServiceType,
        name: String = Communicator.defaultName,
        identity: DeviceIdentity = DeviceIdentity(),
        trustedDevices: TrustedDevices? = nil
    ) {
        self.trustedDevices = trustedDevices
        pairingHost = trustedDevices.map { PairingHost(trustedDevices: $0) }
        communicator = Communicator(serviceType: serviceType, name: name, identity: identity)
    }

    // MARK: Hosting

    /// Publishes this device so others can connect to it.
    ///
    /// - Parameters:
    ///   - txtRecord: Details to publish in the Bonjour TXT record. The session adds a random
    ///     value under the key `session`, so that it can leave itself out of ``peers``.
    ///   - port: The port to listen on, or `nil` for any free port.
    public func startHosting(txtRecord: [String: String] = [:], port: UInt16? = nil) {
        guard hostingTask == nil else { return }
        hostingState = .setup
        hostingRun += 1
        let run = hostingRun
        let txtRecord = txtRecord.merging([Self.sessionKey: sessionID]) { $1 }
        hostingTask = Task { [communicator] in
            do {
                try await communicator.publish(
                    txtRecord: txtRecord,
                    port: port,
                    onStateChange: { [weak session = self] state in
                        Task { @MainActor in
                            guard let session, session.hostingRun == run else { return }
                            session.hostingState = state
                        }
                    },
                    handler: { [weak session = self] connection in
                        try await session?.accept(connection)
                    }
                )
            } catch {
                if !Task.isCancelled { self.lastError = error.localizedDescription }
            }
            if self.hostingRun == run { self.stopHosting() }
        }
    }

    /// Stops publishing this device and closes the connections it accepted. Connections that
    /// this device made stay open.
    public func stopHosting() {
        hostingRun += 1
        hostingTask?.cancel()
        hostingTask = nil
        hostingState = nil
    }

    // MARK: Browsing

    /// Starts looking for other communicators. Results appear in ``peers``.
    public func startBrowsing() {
        guard browsingTask == nil else { return }
        browsingRun += 1
        let run = browsingRun
        browsingTask = Task { [communicator] in
            do {
                for try await peers in communicator.peers() {
                    guard self.browsingRun == run else { return }
                    self.peers = self.others(in: peers)
                }
            } catch {
                if !Task.isCancelled { self.lastError = error.localizedDescription }
            }
            if self.browsingRun == run { self.stopBrowsing() }
        }
    }

    /// The peers apart from this session.
    ///
    /// Just after hosting stops, Bonjour can still list this session but without its TXT record. So
    /// the session remembers under which IDs it was listed.
    func others(in peers: [Peer]) -> [Peer] {
        peers.filter { peer in
            switch peer.txtRecord[Self.sessionKey] {
            case sessionID?:
                ownPeerIDs.insert(peer.id)
                return false
            case nil:
                return !ownPeerIDs.contains(peer.id)
            default:
                // Another device has taken the name.
                ownPeerIDs.remove(peer.id)
                return true
            }
        }
    }

    /// Stops looking for other devices and clears ``peers``.
    public func stopBrowsing() {
        browsingRun += 1
        browsingTask?.cancel()
        browsingTask = nil
        peers = []
    }

    // MARK: Connections

    /// Connects to a peer and starts receiving its messages.
    @discardableResult
    public func connect(to peer: Peer) -> Connection {
        start(communicator.connect(to: peer))
    }

    /// Connects to a host name or IP address and port, for devices that Bonjour cannot see, and
    /// starts receiving messages.
    @discardableResult
    public func connect(host: String, port: UInt16) -> Connection {
        start(communicator.connect(host: host, port: port))
    }

    private func start(_ connection: Connection) -> Connection {
        connectionTasks[connection.id] = Task { await run(connection, isIncoming: false) }
        return connection
    }

    /// Says goodbye on the connection and removes it from ``connections``. Messages that the other
    /// side had already sent still arrive in the ``log``, until it says goodbye too or ten seconds
    /// have passed. A connection in ``pendingConnections`` is cancelled instead.
    public func disconnect(_ connection: Connection) {
        if pendingConnections.contains(connection) {
            connectionTasks[connection.id]?.cancel()
            return
        }
        guard connectionTasks[connection.id] != nil else { return }
        if connections.contains(connection) { record(.disconnected, connection) }
        close(connection)
    }

    private func close(_ connection: Connection) {
        closingConnections.insert(connection.id)
        connections.removeAll { $0 == connection }
        Task {
            await connection.close()
            try? await Task.sleep(for: .seconds(10))
            connectionTasks[connection.id]?.cancel()
        }
    }

    private func record(_ kind: Event.Kind, _ connection: Connection) {
        guard let device = connection.peer else { return }
        events.append(Event(date: .now, kind: kind, device: device))
    }

    /// Stops trying to connect to a device again.
    public func cancel(_ reconnection: Reconnection) {
        connectionTasks[reconnection.id]?.cancel()
    }

    /// Sends a message to one connection, or to every open connection when `connection` is `nil`.
    ///
    /// A message sent just as a connection drops may be lost, and the session doesn't send it again
    /// after it reconnects. If the drop was already noticed, ``lastError`` says so.
    public func send(_ message: Message, to connection: Connection? = nil) async {
        let targets = connection.map { [$0] } ?? connections
        for target in targets {
            do {
                try await target.send(message)
                log.append(Entry(date: .now, direction: .sent, connectionID: target.id, message: message))
            } catch {
                lastError = Connection.isDrop(error)
                    ? "The message wasn’t sent, because the connection to \(target.peer?.displayName ?? "the other device") was lost."
                    : error.localizedDescription
            }
        }
    }

    /// Stops hosting, browsing and every connection.
    public func stop() {
        stopHosting()
        stopBrowsing()
        for connection in pendingConnections + connections {
            disconnect(connection)
        }
        reconnections.forEach(cancel)
    }

    /// Runs a connection that another device made. It gets a task of its own, so that it can say
    /// goodbye after hosting has stopped.
    private func accept(_ connection: Connection) async throws {
        let (ended, continuation) = AsyncStream.makeStream(of: Void.self)
        acceptedConnections.insert(connection.id)
        connectionTasks[connection.id] = Task {
            await run(connection, isIncoming: true)
            continuation.finish()
        }
        // This also returns when hosting stops.
        for await _ in ended {}
        guard Task.isCancelled else { return }
        if connections.contains(connection) {
            disconnect(connection)
        } else {
            connectionTasks[connection.id]?.cancel()
        }
        throw CancellationError()
    }

    /// Runs a connection until it ends. If it drops and this device made it, connects again and
    /// carries on.
    private func run(_ first: Connection, isIncoming: Bool) async {
        var connection = first
        var isReady = false
        // `disconnect(_:)` and `cancel(_:)` find this task by the ID of the connection it is running.
        let task = connectionTasks[first.id]
        while await converse(on: connection, isIncoming: isIncoming, isReady: isReady),
              let next = await reconnect(connection) {
            connectionTasks[connection.id] = nil
            connectionTasks[next.id] = task
            connection = next
            isReady = true
        }
        connectionTasks[connection.id] = nil
    }

    /// Pairs if the session needs to, then receives messages on a connection until it ends.
    ///
    /// - Parameter isReady: Whether the devices have paired on this connection already.
    /// - Returns: Whether the connection dropped and should be made again.
    private func converse(on connection: Connection, isIncoming: Bool, isReady: Bool) async -> Bool {
        defer {
            connections.removeAll { $0 == connection }
            pendingConnections.removeAll { $0 == connection }
            transfers[connection.id] = nil
            acceptedConnections.remove(connection.id)
            closingConnections.remove(connection.id)
        }
        do {
            if !isIncoming, !isReady { pendingConnections.append(connection) }
            if let trustedDevices, let pairingHost, !isReady {
                if isIncoming {
                    // The other device tells its user why pairing failed.
                    guard (try? await pairingHost.admit(connection)) != nil else { return false }
                } else {
                    try await pairingPrompt.pair(connection, using: trustedDevices)
                }
            }
            let device = try await connection.opened()
            // Nothing from here to `record` waits, so whoever sees the connection also sees its event.
            pendingConnections.removeAll { $0 == connection }
            if !closingConnections.contains(connection.id) { connections.append(connection) }
            reconnections.filter { $0.device.identity == device.identity }.forEach(cancel)
            let replacesEarlier = isIncoming && closeEarlierConnections(than: connection)
            if connections.contains(connection) { record(isReady || replacesEarlier ? .reconnected : .connected, connection) }
            while let message = try await connection.receive(progress: { [weak self] transfer in
                Task { @MainActor in self?.transfers[connection.id] = transfer }
            }) {
                transfers[connection.id] = nil
                log.append(Entry(date: .now, direction: .received, connectionID: connection.id, message: message))
            }
            // The other side said goodbye. Say goodbye too, and let what this side sent arrive.
            // It also does that when this device connects again, perhaps before that has finished here,
            // and then the devices are still connected.
            let isReplaced = (connections + pendingConnections).contains {
                $0 != connection && $0.peer?.identity == device.identity
            }
            if connections.contains(connection), !isReplaced { record(.disconnectedByOtherDevice, connection) }
            connections.removeAll { $0 == connection }
            await connection.finish()
            return false
        } catch is CancellationError {
            // The user cancelled pairing.
            return false
        } catch {
            guard !Task.isCancelled, !closingConnections.contains(connection.id) else { return false }
            if Connection.isDrop(error) {
                if connections.contains(connection) { record(.dropped, connection) }
                // The device that made the connection makes it again, or tells its user that it's lost.
                if isIncoming { return false }
                if reconnectionPolicy != nil, connections.contains(connection), connection.peer != nil { return true }
            }
            lastError = error.localizedDescription
            return false
        }
    }

    /// Says goodbye on older connections that the same device made. It has connected again, perhaps
    /// before this device noticed that the older connection had dropped. Returns whether there were
    /// any.
    private func closeEarlierConnections(than connection: Connection) -> Bool {
        let earlier = connections.filter {
            $0 != connection && acceptedConnections.contains($0.id) && $0.peer?.identity == connection.peer?.identity
        }
        earlier.forEach(close)
        return !earlier.isEmpty
    }

    /// Connects again to the device that `connection` was to. Returns `nil` if the session gave up.
    private func reconnect(_ connection: Connection) async -> Connection? {
        guard let policy = reconnectionPolicy, let device = connection.peer else { return nil }
        let id = connection.id
        reconnections.append(Reconnection(id: id, device: device))
        defer { reconnections.removeAll { $0.id == id } }
        do {
            return try await connection.reconnect(using: trustedDevices, policy: policy) { @MainActor [weak self] attempt in
                guard let self, let index = self.reconnections.firstIndex(where: { $0.id == id }) else { return }
                self.reconnections[index].attempt = attempt
            }
        } catch is CancellationError {
            return nil
        } catch {
            let reason = (error as? ReconnectionError).map { " \($0.localizedDescription)" } ?? ""
            lastError = "The connection to \(device.displayName) was lost.\(reason)"
            return nil
        }
    }
}
