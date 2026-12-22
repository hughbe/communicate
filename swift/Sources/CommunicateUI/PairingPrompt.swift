import Communicate
import Foundation
import Observation

/// Asks the user for the code that another device is showing, while a connection pairs.
///
/// Keep one in `@State`, add ``SwiftUICore/View/pairingPrompt(_:)`` to a view, and call
/// ``pair(_:using:)`` for each connection that this device makes. The sheet opens only when a
/// code is needed.
///
/// ```swift
/// @State private var prompt = PairingPrompt()
///
/// var body: some View {
///     ContentView()
///         .pairingPrompt(prompt)
/// }
///
/// func connect(to peer: Peer) async throws {
///     let connection = communicator.connect(to: peer)
///     try await prompt.pair(connection, using: trustedDevices)
/// }
/// ```
@Observable
@MainActor
public final class PairingPrompt {
    /// What to ask the user, or `nil` when no code is needed.
    public private(set) var request: CodeRequest?
    /// Whether the other device is checking a code.
    public private(set) var isChecking = false

    /// The call to ``pair(_:using:)`` that the prompt is for.
    @ObservationIgnored private var current: UUID?
    @ObservationIgnored private var answer: CheckedContinuation<String, any Error>?

    /// Creates a prompt.
    public init() {}

    /// Pairs with the device that `connection` reached, asking the user for a code if one is
    /// needed. If the prompt is already asking about another connection, it gives that one up.
    ///
    /// - Throws: `CancellationError` if the user cancels, or whatever
    ///   `Connection.pair(using:code:)` throws.
    @discardableResult
    public func pair(_ connection: Connection, using trustedDevices: TrustedDevices) async throws -> TrustedDevice {
        let id = UUID()
        defer { end(id) }
        return try await connection.pair(using: trustedDevices) { request in
            try await self.ask(request, for: id)
        }
    }

    /// Sends the code that the user typed. Does nothing unless the prompt is waiting for one.
    public func submit(_ code: String) {
        guard let answer else { return }
        self.answer = nil
        isChecking = true
        answer.resume(returning: code)
    }

    /// Gives up pairing. Does nothing while a code is being checked, which takes a moment.
    public func cancel() {
        guard answer != nil else { return }
        giveUp()
    }

    private func giveUp() {
        current = nil
        request = nil
        isChecking = false
        answer?.resume(throwing: CancellationError())
        answer = nil
    }

    private func ask(_ request: CodeRequest, for id: UUID) async throws -> String {
        if request.isRetry {
            // Another connection may have taken over the prompt while the code was checked.
            guard current == id else { throw CancellationError() }
        } else {
            giveUp()
            current = id
        }
        try Task.checkCancellation()
        self.request = request
        isChecking = false
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { answer = $0 }
        } onCancel: {
            Task { @MainActor in self.end(id) }
        }
    }

    private func end(_ id: UUID) {
        if current == id { giveUp() }
    }
}
