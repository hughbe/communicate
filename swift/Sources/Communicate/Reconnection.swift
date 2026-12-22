import Foundation
import Network

/// How often to try to connect again after a connection drops.
///
/// The limit is a number of tries and not a length of time, because an app that iOS suspends would
/// otherwise come back to find that its time had run out.
public struct ReconnectionPolicy: Sendable, Hashable {
    /// How many times to try before giving up.
    public var maximumAttempts: Int
    /// How long each try may take.
    public var attemptTimeout: Duration
    /// The longest wait between two tries.
    public var maximumDelay: Duration

    /// Creates a policy. The default one keeps trying for between two and four minutes, depending on how
    /// quickly each try fails.
    public init(maximumAttempts: Int = 12, attemptTimeout: Duration = .seconds(10), maximumDelay: Duration = .seconds(15)) {
        self.maximumAttempts = maximumAttempts
        self.attemptTimeout = attemptTimeout
        self.maximumDelay = maximumDelay
    }

    /// How long to wait before a try, counting from 1. The first starts at once, and the waits
    /// after that are 1, 2, 4 and 8 seconds and so on, up to ``maximumDelay``.
    public func delay(beforeAttempt attempt: Int) -> Duration {
        guard attempt > 1 else { return .zero }
        return min(.seconds(1 << min(attempt - 2, 20)), maximumDelay)
    }
}

/// Why a device couldn't be connected to again.
public enum ReconnectionError: Error, Sendable, Equatable, LocalizedError {
    /// The other device made the connection, so only it can connect again. This is also the reason
    /// for a connection that never opened.
    case notPossible
    /// A different device answered.
    case differentDevice
    /// One of the devices no longer trusts the other, so the user has to pair them again.
    case pairingNeeded
    /// The connection dropped again within seconds each time it was made, as often as the policy
    /// allows. The other app may be failing.
    case keepsDropping

    public var errorDescription: String? {
        switch self {
        case .notPossible: "This device can’t make the connection again."
        case .differentDevice: "A different device answered."
        case .pairingNeeded: "The devices need to be paired again."
        case .keepsDropping: "The connection keeps dropping."
        }
    }
}

extension Connection {
    /// A connection that lasts for less time than this counts as another failed try.
    private static let shortestUsefulTime = Duration.seconds(10)

    /// Whether an error means that a connection was cut off, for example because a device left the
    /// network, went to sleep or quit the app. Connecting again may work.
    ///
    /// It returns `false` for a cancelled task and for a device that broke the protocol. The other
    /// device's app may also have failed: an error in its handler looks the same from here.
    public static func isDrop(_ error: any Error) -> Bool {
        error is NWError || error as? ProtocolError == .endedWithoutGoodbye
    }

    /// Connects to the same device again after this connection dropped.
    ///
    /// It keeps trying, with longer and longer waits, until it reaches the device or `policy` runs
    /// out. The new connection is ready for messages. A message that was on its way when the old
    /// connection dropped may not have arrived, and it isn't sent again.
    ///
    /// ```swift
    /// do {
    ///     for try await message in connection.messages { show(message) }
    /// } catch where Connection.isDrop(error) {
    ///     connection = try await connection.reconnect(using: trustedDevices)
    /// }
    /// ```
    ///
    /// If a connection that this method made drops within ten seconds, the next call carries on counting
    /// the tries and waiting longer, so that calling it in a loop doesn't go on for ever.
    ///
    /// The user is never asked for a code. If the device that answers has another
    /// ``PublicIdentity``, or no longer trusts this one, it throws a ``ReconnectionError`` at once.
    ///
    /// - Parameters:
    ///   - trustedDevices: The list that the devices paired with, or `nil` if the app doesn't pair.
    ///   - policy: How often to try.
    ///   - onAttempt: Called before each try with its number, starting from 1.
    /// - Returns: A new connection to the same device.
    /// - Throws: ``ReconnectionError``, `CancellationError` if the task is cancelled, or the error
    ///   from the last try.
    public func reconnect(
        using trustedDevices: TrustedDevices?,
        policy: ReconnectionPolicy = ReconnectionPolicy(),
        onAttempt: (@Sendable (Int) async -> Void)? = nil
    ) async throws -> Connection {
        guard let redial, let device else { throw ReconnectionError.notPossible }
        var attempt = 1
        if let made = reopened.withLock({ $0 }), .now - made.time < Self.shortestUsefulTime { attempt = made.attempt + 1 }
        guard attempt <= policy.maximumAttempts else { throw ReconnectionError.keepsDropping }
        while true {
            try await Task.sleep(for: policy.delay(beforeAttempt: attempt))
            await onAttempt?(attempt)
            do {
                let connection = redial()
                try await connection.reopen(to: device, using: trustedDevices, within: policy.attemptTimeout)
                try Task.checkCancellation()
                connection.reopened.withLock { $0 = (attempt, .now) }
                return connection
            } catch {
                try Task.checkCancellation()
                guard Self.isWorthRetrying(error), attempt < policy.maximumAttempts else { throw error }
                attempt += 1
            }
        }
    }

    private static func isWorthRetrying(_ error: any Error) -> Bool {
        isDrop(error)
            || error as? ProtocolError == .handshakeTimedOut
            // The other device closed the connection while it was starting or stopping.
            || error as? PairingError == .stopped
    }

    /// Waits until this new connection is ready for messages, and checks that it reached `device`.
    private func reopen(to device: RemoteDevice, using trustedDevices: TrustedDevices?, within timeout: Duration) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                guard try await self.opened().identity == device.identity else { throw ReconnectionError.differentDevice }
                guard let trustedDevices else { return }
                guard await trustedDevices.contains(device.identity) else { throw ReconnectionError.pairingNeeded }
                do {
                    try await self.pairWithoutCode(using: trustedDevices)
                } catch PairingError.notTrusted {
                    throw ReconnectionError.pairingNeeded
                }
            }
            group.addTask {
                // The network can't reach the device at the moment. Without this, each try would
                // take the whole timeout.
                for await error in self.unreachable { throw error }
                // The stream also ends when the connection does, and then the first task throws.
                try await Task.sleep(for: timeout)
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ProtocolError.handshakeTimedOut
            }
            try await group.next()
        }
    }
}
