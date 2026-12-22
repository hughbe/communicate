import Foundation
import Network
import Synchronization

/// Turns the bytes that arrive after the handshake back into frames.
///
/// The bytes are records: a two-byte big-endian length and then that many encrypted bytes. The
/// decrypted contents of the records, joined together, are the frames.
struct FrameDecoder: Sendable {
    private var cipher: NoiseCipher
    private var encrypted = Data()
    private var decrypted = Data()

    init(cipher: NoiseCipher) {
        self.cipher = cipher
    }

    mutating func add(_ bytes: Data) {
        encrypted.append(bytes)
    }

    /// The next whole frame, or `nil` if more bytes are needed.
    mutating func next() throws(ProtocolError) -> (type: WireProtocol.FrameType, value: Data)? {
        while true {
            if let prefix = WireProtocol.FramePrefix(decrypted) {
                try prefix.check()
                let end = WireProtocol.framePrefixLength + prefix.length
                if decrypted.count >= end {
                    let value = Data(decrypted.dropFirst(WireProtocol.framePrefixLength).prefix(prefix.length))
                    decrypted = Data(decrypted.dropFirst(end))
                    return (prefix.type, value)
                }
            }
            guard encrypted.count >= 2 else { return nil }
            let length = encrypted.prefix(2).reduce(0) { $0 << 8 | Int($1) }
            guard encrypted.count >= 2 + length else { return nil }
            decrypted.append(try cipher.open(Data(encrypted.dropFirst(2).prefix(length))))
            encrypted = Data(encrypted.dropFirst(2 + length))
        }
    }
}

/// Encrypts frames and sends them one at a time, in the order that ``send(_:endOfStream:)`` was
/// called.
///
/// Records are numbered, so they must reach the network in the order they were encrypted. One
/// task does both for all senders. A caller that is cancelled stops waiting, but a frame that has
/// been encrypted is still sent, because the other side could not decrypt what follows without it.
final class RecordWriter: Sendable {
    private struct Item: Sendable {
        var bytes: Data
        var endOfStream: Bool
        var completion: OneTimeResult<Void>
    }

    private let items: AsyncStream<Item>.Continuation
    private let task: Task<Void, Never>

    init(channel: NetworkConnection<TCP>, cipher: NoiseCipher) {
        let (stream, continuation) = AsyncStream.makeStream(of: Item.self)
        items = continuation
        task = Task {
            var cipher = cipher
            var failure: (any Error)?
            for await item in stream {
                if item.completion.isFinished { continue }
                do {
                    if let failure { throw failure }
                    let records = try Self.records(of: item.bytes, cipher: &cipher)
                    try await channel.send(records, endOfStream: item.endOfStream)
                    item.completion.finish(.success(()))
                } catch {
                    failure = failure ?? error
                    item.completion.finish(.failure(error))
                }
            }
        }
    }

    deinit {
        items.finish()
        task.cancel()
    }

    func send(_ frame: Data, endOfStream: Bool = false) async throws {
        let completion = OneTimeResult<Void>()
        let item = Item(bytes: frame, endOfStream: endOfStream, completion: completion)
        if case .terminated = items.yield(item) { throw CancellationError() }
        try await completion.value
    }

    /// Splits `bytes` into as few records as possible.
    static func records(of bytes: Data, cipher: inout NoiseCipher) throws -> Data {
        var records = Data(capacity: bytes.count + (bytes.count / WireProtocol.maximumRecordContent + 1) * (2 + NoiseCipher.tagLength))
        for start in stride(from: bytes.startIndex, to: bytes.endIndex, by: WireProtocol.maximumRecordContent) {
            let end = min(start + WireProtocol.maximumRecordContent, bytes.endIndex)
            let sealed = try cipher.seal(bytes[start..<end])
            withUnsafeBytes(of: UInt16(sealed.count).bigEndian) { records.append(contentsOf: $0) }
            records.append(sealed)
        }
        return records
    }
}

/// A result that one task produces and another waits for. Cancelling the waiting task ends its
/// wait straight away.
final class OneTimeResult<Value: Sendable>: Sendable {
    private struct State {
        var result: Result<Value, any Error>?
        var continuation: CheckedContinuation<Value, any Error>?
    }

    private let state = Mutex(State())

    var isFinished: Bool { state.withLock { $0.result != nil } }

    /// Sets the result, unless there already is one.
    func finish(_ result: Result<Value, any Error>) {
        let continuation = state.withLock { state -> CheckedContinuation<Value, any Error>? in
            guard state.result == nil else { return nil }
            state.result = result
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(with: result)
    }

    /// The result, once there is one. Only one task may wait for it.
    var value: Value {
        get async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let result = state.withLock { state in
                        if state.result == nil { state.continuation = continuation }
                        return state.result
                    }
                    if let result { continuation.resume(with: result) }
                }
            } onCancel: {
                finish(.failure(CancellationError()))
            }
        }
    }
}

extension Task where Failure == any Error {
    /// The task's value. Unlike `value`, it stops waiting when the calling task is cancelled.
    var valueUnlessCancelled: Success {
        get async throws {
            let result = OneTimeResult<Success>()
            Task<Void, Never> { result.finish(await self.result) }
            return try await result.value
        }
    }
}
