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
    /// Every message sent or received, oldest first.
    public private(set) var log: [Entry] = []
    /// The state of the listener while hosting, or `nil` when not hosting.
    public private(set) var hostingState: Communicator.ListenerState?
    /// The messages that have started to arrive but are not complete, by connection.
    public private(set) var transfers: [Connection.ID: Connection.Transfer] = [:]
    /// The most recent error, for showing to the user.
    public var lastError: String?

    /// The devices that can connect without a code, or `nil` if the session connects to any device.
    public let trustedDevices: TrustedDevices?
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
    private let sessionID = UUID().uuidString

    private var hostingTask: Task<Void, Never>?
    private var browsingTask: Task<Void, Never>?
    /// Counts calls to start and stop, so that a task that was stopped can't change the state of
    /// one that started after it.
    private var hostingRun = 0
    private var browsingRun = 0
    private var connectionTasks: [Connection.ID: Task<Void, Never>] = [:]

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
                        await session?.accept(connection)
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
                    self.peers = peers.filter { $0.txtRecord[Self.sessionKey] != self.sessionID }
                }
            } catch {
                if !Task.isCancelled { self.lastError = error.localizedDescription }
            }
            if self.browsingRun == run { self.stopBrowsing() }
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

    /// Says goodbye on the connection. The session keeps receiving until the other side says
    /// goodbye too, or for ten seconds, and then forgets the connection. A connection in
    /// ``pendingConnections`` is cancelled instead.
    public func disconnect(_ connection: Connection) {
        if pendingConnections.contains(connection) {
            connectionTasks[connection.id]?.cancel()
            return
        }
        Task {
            await connection.close()
            try? await Task.sleep(for: .seconds(10))
            connectionTasks[connection.id]?.cancel()
        }
    }

    /// Sends a message to one connection, or to every open connection when `connection` is `nil`.
    public func send(_ message: Message, to connection: Connection? = nil) async {
        let targets = connection.map { [$0] } ?? connections
        for target in targets {
            do {
                try await target.send(message)
                log.append(Entry(date: .now, direction: .sent, connectionID: target.id, message: message))
            } catch {
                lastError = error.localizedDescription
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
    }

    /// Runs a connection that another device made. It gets a task of its own so that
    /// ``disconnect(_:)`` can end it.
    private func accept(_ connection: Connection) async {
        let task = Task { await run(connection, isIncoming: true) }
        connectionTasks[connection.id] = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Pairs if the session needs to, then receives messages on a connection until it ends.
    private func run(_ connection: Connection, isIncoming: Bool) async {
        defer {
            connections.removeAll { $0 == connection }
            pendingConnections.removeAll { $0 == connection }
            transfers[connection.id] = nil
            connectionTasks[connection.id] = nil
        }
        do {
            if let trustedDevices, let pairingHost {
                if isIncoming {
                    // The other device tells its user why pairing failed.
                    guard (try? await pairingHost.admit(connection)) != nil else { return }
                } else {
                    pendingConnections.append(connection)
                    try await pairingPrompt.pair(connection, using: trustedDevices)
                    pendingConnections.removeAll { $0 == connection }
                }
            }
            connections.append(connection)
            while let message = try await connection.receive(progress: { [weak self] transfer in
                Task { @MainActor in self?.transfers[connection.id] = transfer }
            }) {
                transfers[connection.id] = nil
                log.append(Entry(date: .now, direction: .received, connectionID: connection.id, message: message))
            }
            // The other side said goodbye. Say goodbye too, and let what this side sent arrive.
            await connection.finish()
        } catch is CancellationError {
            // The user cancelled pairing.
        } catch {
            if !Task.isCancelled { lastError = error.localizedDescription }
        }
    }
}
