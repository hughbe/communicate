import Foundation

/// The numbers that both sides of pairing use, for apps that show their own screens.
public enum Pairing {
    /// The number of digits in a code.
    public static let codeLength = 6
    /// How many codes the user can try before the devices have to connect again.
    public static let attemptsPerCode = 3

    /// How long each side waits for an answer that doesn't depend on the user.
    static let replyTimeout = Duration.seconds(10)

    /// The digits in what the user typed, as the digits 0 to 9. Leaves out spaces and dashes.
    package static func digits(in typed: String) -> String {
        typed.compactMap(\.wholeNumberValue).filter { 0...9 ~= $0 }.map(String.init).joined()
    }
}

/// Why two devices didn't pair.
public enum PairingError: Error, Sendable, Equatable, LocalizedError {
    /// The user of the device that showed the code turned the request down.
    case declined
    /// The device isn't accepting new devices now. It may have seen too many wrong codes, or too
    /// many devices are waiting.
    case unavailable
    /// The code was on screen for too long before the right one was typed.
    case expired
    /// The last code the user could try was wrong too.
    case tooManyWrongCodes
    /// The other device accepted the code but couldn't prove that it knew it. It may be pretending
    /// to be the device that shows the code.
    case unverified
    /// The other device closed the connection before pairing finished.
    case stopped
    /// The other device's app doesn't pair. It must use ``PairingHost`` or
    /// ``Connection/pair(using:code:)`` too.
    case notPaired
    /// The device that was connected to no longer trusts the other one, whose user wasn't there to
    /// type a code.
    case notTrusted

    public var errorDescription: String? {
        switch self {
        case .declined: "The other device declined to pair."
        case .unavailable: "The other device isn’t accepting new devices right now. Try again in a few minutes."
        case .expired: "The code wasn’t entered in time. Connect again to get a new code."
        case .tooManyWrongCodes: "The code was wrong too many times. Connect again to get a new code."
        case .unverified: "The other device couldn’t prove that it showed the code, so it may not be the device you expected."
        case .stopped: "The other device stopped pairing."
        case .notPaired: "The other device’s app doesn’t pair with this one."
        case .notTrusted: "The devices no longer trust each other, so they have to be paired again."
        }
    }
}

/// Asks the app for the code that the other device is showing.
public struct CodeRequest: Sendable, Hashable {
    /// The device that shows the code. Its name isn't verified until the code has been checked.
    public var device: RemoteDevice
    /// How many codes the user can still try, counting this one.
    public var attemptsLeft: Int
    /// Whether the user has just typed a wrong code.
    public var isRetry: Bool

    /// Creates a request, for example for a preview.
    public init(device: RemoteDevice, attemptsLeft: Int = Pairing.attemptsPerCode, isRetry: Bool = false) {
        self.device = device
        self.attemptsLeft = attemptsLeft
        self.isRetry = isRetry
    }
}

/// The value of a pairing frame. <doc:Protocol> describes the order they are sent in.
enum PairingMessage: Codable, Sendable, Hashable {
    /// The device that connected asks to be let in. It says whether it trusts the host already, and
    /// whether someone can type a code on it now.
    case request(trusted: Bool, canEnterCode: Bool = true)
    /// The devices trust each other, so no code is needed.
    case accepted
    /// The host is showing a code.
    case codeNeeded(attemptsLeft: Int)
    /// A ``CodeExchange/share``.
    case share(Data)
    /// The value of a ``CodeExchange/Proof``.
    case proof(Data)
    /// The code was wrong.
    case wrongCode(attemptsLeft: Int)
    /// The host won't pair.
    case refused(Refusal)

    enum Refusal: String, Codable, Sendable {
        case declined, expired, unavailable, notTrusted, notPaired

        var error: PairingError {
            switch self {
            case .declined: .declined
            case .expired: .expired
            case .unavailable: .unavailable
            case .notTrusted: .notTrusted
            case .notPaired: .notPaired
            }
        }
    }

    private enum CodingKeys: CodingKey {
        case type, trusted, canEnterCode, attemptsLeft, value, reason
    }

    private enum Kind: String, Codable {
        case request, accepted, codeNeeded, share, proof, wrongCode, refused
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .type) {
        case .request:
            self = .request(
                trusted: try container.decode(Bool.self, forKey: .trusted),
                canEnterCode: try container.decodeIfPresent(Bool.self, forKey: .canEnterCode) ?? true
            )
        case .accepted: self = .accepted
        case .codeNeeded: self = .codeNeeded(attemptsLeft: try container.decode(Int.self, forKey: .attemptsLeft))
        case .share: self = .share(try container.decode(Data.self, forKey: .value))
        case .proof: self = .proof(try container.decode(Data.self, forKey: .value))
        case .wrongCode: self = .wrongCode(attemptsLeft: try container.decode(Int.self, forKey: .attemptsLeft))
        // A later version may add reasons.
        case .refused: self = .refused((try? container.decode(Refusal.self, forKey: .reason)) ?? .unavailable)
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .request(let trusted, let canEnterCode):
            try container.encode(Kind.request, forKey: .type)
            try container.encode(trusted, forKey: .trusted)
            if !canEnterCode { try container.encode(false, forKey: .canEnterCode) }
        case .accepted:
            try container.encode(Kind.accepted, forKey: .type)
        case .codeNeeded(let attemptsLeft):
            try container.encode(Kind.codeNeeded, forKey: .type)
            try container.encode(attemptsLeft, forKey: .attemptsLeft)
        case .share(let value):
            try container.encode(Kind.share, forKey: .type)
            try container.encode(value, forKey: .value)
        case .proof(let value):
            try container.encode(Kind.proof, forKey: .type)
            try container.encode(value, forKey: .value)
        case .wrongCode(let attemptsLeft):
            try container.encode(Kind.wrongCode, forKey: .type)
            try container.encode(attemptsLeft, forKey: .attemptsLeft)
        case .refused(let reason):
            try container.encode(Kind.refused, forKey: .type)
            try container.encode(reason, forKey: .reason)
        }
    }
}

extension Connection {
    /// Pairs with the device this one connected to, which must call ``PairingHost/admit(_:)``.
    ///
    /// Call it once, before you send or receive messages. If the devices already trust each other
    /// it returns straight away. Otherwise the other device shows a code, and `code` is called to ask
    /// the user for it. After a wrong code it is called again, up to three times in all.
    ///
    /// ```swift
    /// let connection = communicator.connect(to: peer)
    /// let device = try await connection.pair(using: trustedDevices) { request in
    ///     try await askUser("Enter the code shown on \(request.device.name)")
    /// }
    /// try await connection.send(.text("Hello"))
    /// ```
    ///
    /// When it returns, the other device has proved that it is one that the user paired with. If it
    /// throws, the connection is closed and must not be used.
    ///
    /// - Parameters:
    ///   - trustedDevices: The devices to connect to without a code. A device that pairs is added.
    ///   - code: Returns the code that the user typed. Throw from it if the user gives up. Its task
    ///     is cancelled if the other device stops first, so it must return or throw when that
    ///     happens. `PairingPrompt` in CommunicateUI does this for you.
    /// - Returns: The device at the other end.
    /// - Throws: ``PairingError`` if the devices didn't pair, the error that `code` threw, or an
    ///   error from the connection.
    @discardableResult
    public func pair(
        using trustedDevices: TrustedDevices,
        code: @escaping @MainActor @Sendable (CodeRequest) async throws -> String
    ) async throws -> TrustedDevice {
        do {
            return try await pairAsClient(using: trustedDevices, code: code)
        } catch {
            await finish(timeout: .seconds(2))
            throw error
        }
    }

    /// Pairs without asking the user for a code, which works only if the devices trust each other.
    /// Otherwise it throws ``PairingError/notTrusted``.
    func pairWithoutCode(using trustedDevices: TrustedDevices) async throws {
        do {
            _ = try await pairAsClient(using: trustedDevices, code: nil)
        } catch {
            await finish(timeout: .seconds(2))
            throw error
        }
    }

    private func pairAsClient(
        using trustedDevices: TrustedDevices,
        code: (@MainActor @Sendable (CodeRequest) async throws -> String)?
    ) async throws -> TrustedDevice {
        let host = try await opened()
        let isTrusted = await trustedDevices.contains(host.identity)
        try await sendPairing(.request(trusted: isTrusted, canEnterCode: code != nil))

        var request: CodeRequest
        switch try await receivePairing(within: Pairing.replyTimeout) {
        case .accepted:
            // A device that this one doesn't trust can't let itself off showing a code.
            guard isTrusted, let device = await trustedDevices.recognize(host) else { throw ProtocolError.malformedFrame }
            return device
        case .codeNeeded(let attemptsLeft) where attemptsLeft > 0:
            request = CodeRequest(device: host, attemptsLeft: min(attemptsLeft, Pairing.attemptsPerCode))
        default:
            throw ProtocolError.malformedFrame
        }
        guard let code else { throw PairingError.notTrusted }

        while true {
            let (exchange, share) = try await exchangeShares(for: request, code: code)
            let proof = try exchange.proof(for: share)
            try await sendPairing(.proof(proof.value))
            switch try await receivePairing(within: Pairing.replyTimeout) {
            case .proof(let value):
                guard proof.matches(value) else { throw PairingError.unverified }
                return await trustedDevices.trust(host)
            case .wrongCode(let attemptsLeft):
                // A device that pretends to be the host gets one guess at the code for each code
                // the user types, so don't let it ask for more of them than a real one would.
                request.attemptsLeft = min(attemptsLeft, request.attemptsLeft - 1)
                request.isRetry = true
                guard request.attemptsLeft > 0 else { throw PairingError.tooManyWrongCodes }
            default:
                throw ProtocolError.malformedFrame
            }
        }
    }

    /// Asks for a code and swaps shares. Keeps reading while the user types, to notice at once if
    /// the host stops.
    private func exchangeShares(
        for request: CodeRequest,
        code: @escaping @MainActor @Sendable (CodeRequest) async throws -> String
    ) async throws -> (CodeExchange, Data) {
        enum Event {
            case typed(Result<String, any Error>)
            case received(PairingMessage)
        }
        return try await withThrowingTaskGroup(of: Event.self) { group in
            defer { group.cancelAll() }
            group.addTask { .received(try await self.receivePairing()) }
            group.addTask {
                do {
                    return .typed(.success(try await code(request)))
                } catch {
                    return .typed(.failure(error))
                }
            }
            guard case .typed(let typed) = try await group.next() else { throw ProtocolError.malformedFrame }
            if case .failure = typed {
                // Before the read is cancelled, because the connection can't be used after that.
                await self.close()
            }
            let exchange = try await self.codeExchange(code: Pairing.digits(in: try typed.get()), role: .typesCode)
            try await self.sendPairing(.share(exchange.share))
            group.addTask {
                try await Task.sleep(for: Pairing.replyTimeout)
                throw ProtocolError.handshakeTimedOut
            }
            guard case .received(.share(let share)) = try await group.next() else { throw ProtocolError.malformedFrame }
            return (exchange, share)
        }
    }

    func receivePairing(within timeout: Duration) async throws -> PairingMessage {
        try await Self.withTimeout(timeout) { try await self.receivePairing() }
    }
}
