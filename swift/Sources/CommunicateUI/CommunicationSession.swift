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

    /// The communicators found on the local network while browsing.
    public private(set) var peers: [Peer] = []
    /// The open connections, both those this device made and those it accepted.
    public private(set) var connections: [Connection] = []
    /// Every message sent or received, oldest first.
    public private(set) var log: [Entry] = []
    /// The state of the listener while hosting, or `nil` when not hosting.
    public private(set) var hostingState: Communicator.ListenerState?
    /// The messages that have started to arrive but are not complete, by connection.
    public private(set) var transfers: [Connection.ID: Connection.Transfer] = [:]
    /// The most recent error, for showing to the user.
    public var lastError: String?

    /// Whether the session is publishing this device for others to connect to.
    public var isHosting: Bool { hostingTask != nil }
    /// Whether the session is looking for other devices.
    public var isBrowsing: Bool { browsingTask != nil }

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
    public init(
        serviceType: ServiceType,
        name: String = Communicator.defaultName,
        identity: DeviceIdentity = DeviceIdentity()
    ) {
        communicator = Communicator(serviceType: serviceType, name: name, identity: identity)
    }

    // MARK: Hosting

    /// Publishes this device so others can connect to it.
    public func startHosting(txtRecord: [String: String] = [:], port: UInt16? = nil) {
        guard hostingTask == nil else { return }
        hostingState = .setup
        hostingRun += 1
        let run = hostingRun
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
                    self.peers = peers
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
        let connection = communicator.connect(to: peer)
        connectionTasks[connection.id] = Task { await run(connection) }
        return connection
    }

    /// Says goodbye on the connection. The session keeps receiving until the other side says
    /// goodbye too, or for ten seconds, and then forgets the connection.
    public func disconnect(_ connection: Connection) {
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
        for connection in connections {
            disconnect(connection)
        }
    }

    /// Runs a connection that another device made. It gets a task of its own so that
    /// ``disconnect(_:)`` can end it.
    private func accept(_ connection: Connection) async {
        let task = Task { await run(connection) }
        connectionTasks[connection.id] = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Receives messages on a connection until it ends.
    private func run(_ connection: Connection) async {
        connections.append(connection)
        defer {
            connections.removeAll { $0 == connection }
            transfers[connection.id] = nil
            connectionTasks[connection.id] = nil
        }
        do {
            while let message = try await connection.receive(progress: { [weak self] transfer in
                Task { @MainActor in self?.transfers[connection.id] = transfer }
            }) {
                transfers[connection.id] = nil
                log.append(Entry(date: .now, direction: .received, connectionID: connection.id, message: message))
            }
            // The other side said goodbye. Say goodbye too, and let what this side sent arrive.
            await connection.finish()
        } catch {
            if !Task.isCancelled { lastError = error.localizedDescription }
        }
    }
}
