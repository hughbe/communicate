import Foundation
import Network
import Synchronization

/// A TCP connection that tasks can send and receive on.
///
/// Cancelling a send or a receive closes the channel, and so does releasing the channel. Sends and
/// receives on a closed channel throw.
///
/// This uses `NWConnection` instead of the newer `NetworkConnection`. On macOS 26 and 27,
/// `NetworkConnection` starts again in the background if a cancelled task uses it, or if anything
/// uses it after a cancelled receive. If it has been released by then, the Network framework stops the
/// app with "Neither nw nor nwGroup is initialized". `NWConnection` starts only when it is told to.
final class Channel: Sendable {
    typealias State = NWConnection.State

    struct Received: Sendable {
        var content: Data
        /// Whether the other side has ended its stream, so that nothing more will arrive.
        var endOfStream: Bool
    }

    private let connection: NWConnection
    private let hasStarted = Mutex(false)
    /// Whether a task that used the channel was cancelled.
    private let isClosed = Mutex(false)

    /// Takes over a connection that hasn't been started.
    init(_ connection: NWConnection) {
        self.connection = connection
        onStateChange { _ in }
    }

    convenience init(to endpoint: NWEndpoint, using parameters: NWParameters = .tcp) {
        self.init(NWConnection(to: endpoint, using: parameters))
    }

    deinit {
        connection.cancel()
    }

    var state: State { connection.state }
    var remoteEndpoint: NWEndpoint? { connection.currentPath?.remoteEndpoint ?? connection.endpoint }

    /// Calls `handler` each time the state changes. Set this before the first send or receive.
    ///
    /// The system sometimes picks a local port that is still in use, and then the connection waits until
    /// the network changes. This tries again for about two seconds before it tells `handler`.
    func onStateChange(_ handler: @escaping @Sendable (State) -> Void) {
        let tries = Atomic(0)
        connection.stateUpdateHandler = { [weak connection] state in
            if case .waiting(.posix(.EADDRINUSE)) = state, tries.add(1, ordering: .relaxed).newValue <= 20 {
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) { [weak connection] in
                    connection?.restart()
                }
                return
            }
            handler(state)
        }
    }

    /// Opens the channel. The first send or receive does this too.
    private func startIfNeeded() {
        hasStarted.withLock { hasStarted in
            guard !hasStarted else { return }
            hasStarted = true
            connection.start(queue: DispatchQueue(label: "Communicate channel"))
        }
    }

    /// Sends bytes and waits until the network has accepted them. Before the channel has opened, this
    /// also waits for that.
    ///
    /// - Parameter endOfStream: Whether to end this side's stream after the bytes.
    func send(_ content: Data, endOfStream: Bool = false) async throws {
        startIfNeeded()
        try await cancellable { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(
                content: content.isEmpty ? nil : content,
                contentContext: endOfStream ? .finalMessage : .defaultMessage,
                isComplete: endOfStream,
                completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }
            )
        }
    }

    /// Waits for bytes. Returns fewer than `atLeast` only if the other side ended its stream.
    func receive(atLeast: Int, atMost: Int) async throws -> Received {
        startIfNeeded()
        let received: Received = try await cancellable { continuation in
            connection.receive(minimumIncompleteLength: atLeast, maximumLength: atMost) { content, _, isComplete, error in
                if let content, !content.isEmpty {
                    // If there is also an error, the next receive throws it.
                    continuation.resume(returning: Received(content: content, endOfStream: isComplete))
                } else if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: Received(content: Data(), endOfStream: isComplete))
                }
            }
        }
        // `NWConnection` ends a cancelled receive like the end of the stream, without an error.
        if received.content.count < atLeast, isClosed.withLock({ $0 }) {
            try Task.checkCancellation()
            throw NWError.posix(.ECANCELED)
        }
        return received
    }

    /// Runs one operation. Cancelling the task closes the connection, which makes the operation fail.
    private func cancellable<Value: Sendable>(_ operation: (CheckedContinuation<Value, any Error>) -> Void) async throws -> Value {
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation(operation)
            } onCancel: {
                isClosed.withLock { $0 = true }
                connection.cancel()
            }
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }
}

/// Accepts TCP connections until the calling task is cancelled or the listener fails, and then waits
/// until the listener has closed. An error that `handler` throws ends only its own connection.
func listen(
    on port: NWEndpoint.Port = .any,
    service: NWListener.Service? = nil,
    using parameters: NWParameters = .tcp,
    onStateChange: (@Sendable (NWListener.State, NWEndpoint.Port?) -> Void)? = nil,
    handler: @escaping @Sendable (Channel) async throws -> Void
) async throws {
    let listener = try NWListener(using: parameters, on: port)
    listener.service = service
    let (channels, continuation) = AsyncThrowingStream.makeStream(of: Channel.self)
    let (closed, closedContinuation) = AsyncStream.makeStream(of: Never.self)
    listener.newConnectionHandler = { continuation.yield(Channel($0)) }
    listener.stateUpdateHandler = { [weak listener] state in
        onStateChange?(state, listener?.port)
        switch state {
        case .failed(let error):
            continuation.finish(throwing: error)
            listener?.cancel()
        case .cancelled:
            continuation.finish()
            closedContinuation.finish()
        default:
            break
        }
    }
    listener.start(queue: DispatchQueue(label: "Communicate listener"))

    let result: Result<Void, any Error>
    do {
        try await withThrowingDiscardingTaskGroup { connections in
            for try await channel in channels {
                connections.addTask { try? await handler(channel) }
            }
            try Task.checkCancellation()
        }
        result = .success(())
    } catch {
        result = .failure(error)
    }
    listener.cancel()
    // Not cancelled with this task, so that the port is free when this returns.
    await Task { for await _ in closed {} }.value
    try result.get()
}
