import Foundation
import Observation

/// Lets devices connect to this one only after the user has paired them.
///
/// Make one for the whole app and call ``admit(_:)`` first in the handler that you pass to
/// ``Communicator/host(advertise:txtRecord:port:onStateChange:onConnectionError:handler:)``. It
/// returns once the device at the other end is one that the user has paired. The other device calls
/// ``Connection/pair(using:code:)``.
///
/// ```swift
/// let pairing = PairingHost(trustedDevices: TrustedDevices())
/// try await communicator.host { connection in
///     let device = try await pairing.admit(connection)
///     for try await message in connection.messages {
///         print(device.name, message.text ?? "")
///     }
/// }
/// ```
///
/// When a new device connects, ``requests`` holds the code to show. The user types it on the other
/// device. The code is never sent, and a wrong one tells the other device only that it was wrong.
///
/// Anyone on the network can ask to pair, so guessing is limited: a device can try three codes on
/// each connection, all devices together can try ten wrong codes in ten minutes, and three devices
/// can wait at once. A code is shown for five minutes at most.
@Observable
@MainActor
public final class PairingHost {
    /// A device that is waiting for the user to type a code on it.
    public struct Request: Identifiable, Sendable, Hashable {
        public let id = UUID()
        /// The device that asked. Its name isn't verified, because any device can claim any name.
        public var device: RemoteDevice
        /// The code to show. The user types it on the other device.
        public var code: String

        /// Creates a request, for example for a preview.
        public init(device: RemoteDevice, code: String) {
            self.device = device
            self.code = code
        }
    }

    /// How many wrong codes are accepted from all devices together within ``wrongCodePeriod``.
    /// After that no device can pair for a while, so that a program on the network can't connect
    /// again and again until it guesses a code.
    static let wrongCodeLimit = 10
    /// How long a wrong code counts towards ``wrongCodeLimit``.
    static let wrongCodePeriod = Duration.seconds(600)
    /// How many devices can wait for a code at once.
    static let requestLimit = 3

    /// The devices that are waiting for a code, oldest first. Show each one's code to the user.
    public private(set) var requests: [Request] = []
    /// Whether devices that aren't trusted can ask to pair. Trusted devices can connect either way.
    public var acceptsNewDevices = true
    /// The devices that can connect without a code.
    public let trustedDevices: TrustedDevices

    @ObservationIgnored private let codeLifetime: Duration
    @ObservationIgnored private var refusals: [Request.ID: AsyncStream<PairingMessage.Refusal>.Continuation] = [:]
    @ObservationIgnored private var wrongCodes: [UUID: ContinuousClock.Instant] = [:]

    /// Creates a host that lets in `trustedDevices` and adds the devices that pair to them.
    public convenience init(trustedDevices: TrustedDevices) {
        self.init(trustedDevices: trustedDevices, codeLifetime: .seconds(300))
    }

    init(trustedDevices: TrustedDevices, codeLifetime: Duration) {
        self.trustedDevices = trustedDevices
        self.codeLifetime = codeLifetime
    }

    /// Waits until the device at the other end of a connection is trusted.
    ///
    /// Call it once, before you send or receive messages. If the devices already trust each other
    /// it returns straight away. Otherwise it adds to ``requests`` and waits for the user to type
    /// the code. If it throws, the connection is closed, so let the error end your handler.
    ///
    /// - Returns: The device, which is now one of the ``trustedDevices``.
    /// - Throws: ``PairingError`` if the device didn't pair, or an error from the connection.
    @discardableResult
    public func admit(_ connection: Connection) async throws -> TrustedDevice {
        do {
            return try await pair(connection)
        } catch {
            if error as? PairingError == .notPaired { try? await connection.sendPairing(.refused(.notPaired)) }
            // Gives the reason time to arrive.
            await connection.finish(timeout: .seconds(2))
            throw error
        }
    }

    /// Turns down a device that is waiting for a code.
    public func decline(_ request: Request) {
        refuse(request.id, .declined)
    }

    // MARK: Pairing

    private func pair(_ connection: Connection) async throws -> TrustedDevice {
        let device = try await connection.opened()
        guard case .request(let trustsThisDevice, let canEnterCode) = try await connection.receivePairing(within: Pairing.replyTimeout) else {
            throw ProtocolError.malformedFrame
        }
        if trustsThisDevice, let trusted = trustedDevices.recognize(device) {
            try await connection.sendPairing(.accepted)
            return trusted
        }
        guard canEnterCode else {
            try await connection.sendPairing(.refused(.notTrusted))
            throw PairingError.notTrusted
        }
        // A device that lost its connection may be asking again.
        for earlier in requests where earlier.device.identity == device.identity { refuse(earlier.id, .expired) }
        guard acceptsNewDevices, !hasTooManyWrongCodes, requests.count < Self.requestLimit else {
            try await connection.sendPairing(.refused(.unavailable))
            throw PairingError.unavailable
        }

        let request = Request(device: device, code: String(format: "%0\(Pairing.codeLength)d", Int.random(in: 0..<1_000_000)))
        let (refused, continuation) = AsyncStream.makeStream(of: PairingMessage.Refusal.self)
        requests.append(request)
        refusals[request.id] = continuation
        let expiry = Task {
            try await Task.sleep(for: codeLifetime)
            refuse(request.id, .expired)
        }
        defer {
            expiry.cancel()
            finish(request.id)
        }

        try await connection.sendPairing(.codeNeeded(attemptsLeft: Pairing.attemptsPerCode))
        return try await withThrowingTaskGroup(of: TrustedDevice?.self) { group in
            defer { group.cancelAll() }
            group.addTask { try await self.checkCodes(for: request, on: connection) }
            group.addTask {
                for await refusal in refused {
                    // The other task is still reading. That can't be cancelled yet, because it
                    // would close the connection before this arrives.
                    try await connection.sendPairing(.refused(refusal))
                    try await Task.sleep(for: .seconds(2))
                    throw refusal.error
                }
                return nil
            }
            while let result = try await group.next() {
                if let result { return result }
            }
            throw PairingError.stopped
        }
    }

    /// Checks codes until one is right. The device is trusted in the same step that finds that the
    /// request is still open, so a request that was declined can't succeed.
    private func checkCodes(for request: Request, on connection: Connection) async throws -> TrustedDevice {
        var refusal: PairingError { refusedRequests[request.id]?.error ?? .stopped }
        var attemptsLeft = Pairing.attemptsPerCode
        do {
            while true {
                guard case .share(let share) = try await connection.receivePairing() else { throw ProtocolError.malformedFrame }
                guard isOpen(request) else { throw refusal }
                guard !hasTooManyWrongCodes else {
                    try await connection.sendPairing(.refused(.unavailable))
                    throw PairingError.unavailable
                }
                // Count the attempt now. A device that hangs up before it sends its proof may have
                // used this one to test a guess.
                let attempt = UUID()
                attemptsLeft -= 1
                wrongCodes[attempt] = .now
                let exchange = try await connection.codeExchange(code: request.code, role: .showsCode)
                let proof = try exchange.proof(for: share)
                try await connection.sendPairing(.share(exchange.share))

                guard case .proof(let value) = try await connection.receivePairing(within: Pairing.replyTimeout) else {
                    throw ProtocolError.malformedFrame
                }
                guard isOpen(request) else { throw refusal }
                if proof.matches(value) {
                    // The attempt that was counted turned out to be right.
                    wrongCodes[attempt] = nil
                    let trusted = trustedDevices.trust(request.device)
                    finish(request.id)
                    try await connection.sendPairing(.proof(proof.value))
                    return trusted
                }
                try await connection.sendPairing(.wrongCode(attemptsLeft: attemptsLeft))
                if attemptsLeft == 0 { throw PairingError.tooManyWrongCodes }
            }
        } catch {
            // The other device closes the connection when it is refused.
            throw refusedRequests[request.id]?.error ?? error
        }
    }

    /// Why requests that are still ending were refused.
    @ObservationIgnored private var refusedRequests: [Request.ID: PairingMessage.Refusal] = [:]

    private func isOpen(_ request: Request) -> Bool {
        requests.contains { $0.id == request.id }
    }

    private func refuse(_ id: Request.ID, _ reason: PairingMessage.Refusal) {
        guard let continuation = refusals.removeValue(forKey: id) else { return }
        requests.removeAll { $0.id == id }
        refusedRequests[id] = reason
        continuation.yield(reason)
        continuation.finish()
    }

    private func finish(_ id: Request.ID) {
        requests.removeAll { $0.id == id }
        refusedRequests[id] = nil
        refusals.removeValue(forKey: id)?.finish()
    }

    private var hasTooManyWrongCodes: Bool {
        wrongCodes = wrongCodes.filter { ContinuousClock.now - $0.value <= Self.wrongCodePeriod }
        return wrongCodes.count >= Self.wrongCodeLimit
    }
}
