import Foundation
import Network
import UniformTypeIdentifiers

/// The Communicate protocol, version 1.
///
/// <doc:Protocol> is the full specification, with byte diagrams and a worked example. This
/// type implements the frames. You only need it to write tests or to inspect frames, because
/// ``Connection`` and ``Communicator`` handle the protocol for you.
///
/// Each frame has a one-byte type, a four-byte big-endian length, and a value. A connection
/// starts with two kinds of frame that are not encrypted:
///
/// - ``FrameType/hello``: the first frame each side sends. Its value is a JSON ``Hello``
///   that names the protocol version.
/// - ``FrameType/handshake``: carries one of the three messages that agree on encryption keys
///   and prove each side's ``PublicIdentity``.
///
/// Everything after the handshake is encrypted:
///
/// - ``FrameType/header``: starts a message. Its value is a JSON ``MessageHeader`` with
///   the message's ID, content type, name, metadata and content length.
/// - ``FrameType/chunk``: carries part of a message's content. Its value is the message
///   ID as a big-endian `UInt32` followed by up to ``chunkSize`` bytes.
/// - ``FrameType/pairing``: carries one step of pairing, as JSON. Only sent by apps that use
///   ``PairingHost``, before any message.
/// - ``FrameType/goodbye``: has no value. The sender has nothing more to send and ends its
///   TCP stream after it.
///
/// JSON values are UTF-8 with keys sorted. Because chunks carry their message's ID, a
/// sender can interleave messages, so a short message does not wait behind a large file.
public enum WireProtocol {
    /// The protocol version this library speaks. A connection to a device that sends a
    /// different version fails with ``ProtocolError/unsupportedVersion(_:)``.
    public static let version = 1

    /// The largest number of content bytes in one chunk frame.
    public static let chunkSize = 256 * 1024

    /// The largest header frame value a receiver accepts.
    public static let maximumHeaderSize = 1 << 20

    /// The largest chunk frame value a receiver accepts, including the message ID.
    public static let maximumChunkFrameSize = (16 << 20) + 4

    /// The largest pairing frame value a receiver accepts.
    public static let maximumPairingSize = 4096

    /// The largest hello or handshake frame value a receiver accepts.
    public static let maximumHandshakeSize = 65_535

    /// The most frame bytes that fit in one encrypted record.
    static let maximumRecordContent = 65_535 - NoiseCipher.tagLength

    /// How long a connection waits for the other side to finish the handshake.
    static let handshakeTimeout = Duration.seconds(10)

    /// Both sides mix this into the handshake, which fails if they disagree about it.
    static let prologue = Data("communicate \(version)".utf8)

    /// The size of the type and length that start every frame.
    public static let framePrefixLength = 5

    /// The type byte at the start of each frame.
    public enum FrameType: Int, Sendable {
        /// Names the protocol. Always the first frame on a connection.
        case hello = 1
        /// Starts a message.
        case header = 2
        /// Carries part of a message's content.
        case chunk = 3
        /// Says the sender has nothing more to send.
        case goodbye = 4
        /// Carries a handshake message.
        case handshake = 5
        /// Carries one step of pairing.
        case pairing = 6
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    /// The protocol stack, for listeners and connections. Framing happens in ``Connection``
    /// rather than in a Network framework framer, so that a connection can end its stream
    /// without writing a frame.
    ///
    /// TCP keepalive notices within about 25 seconds when the other device has left the network
    /// without closing the connection, which would otherwise look like silence.
    static func stack() -> TCP {
        TCP()
            .noDelay(true)
            .keepalive(idleTimeInSeconds: 10, count: 3, intervalInSeconds: 5)
    }

    /// Encodes a whole frame: the type, the value's length as a big-endian `UInt32`, and the value.
    public static func frame(_ type: FrameType, _ value: Data) -> Data {
        var frame = Data(capacity: framePrefixLength + value.count)
        frame.append(UInt8(type.rawValue))
        withUnsafeBytes(of: UInt32(value.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(value)
        return frame
    }

    /// The type and length at the start of a frame.
    struct FramePrefix {
        var type: FrameType
        var length: Int
        private let rawType: UInt8

        /// Reads the prefix at the start of `data`, or returns `nil` if it isn't all there yet. An
        /// unknown type is reported by ``check()``.
        init?(_ data: Data) {
            guard data.count >= framePrefixLength else { return nil }
            rawType = data[data.startIndex]
            type = FrameType(rawValue: Int(rawType)) ?? .goodbye
            length = data.dropFirst().prefix(4).reduce(0) { $0 << 8 | Int($1) }
        }

        /// Throws if this side doesn't accept such a frame.
        func check() throws(ProtocolError) {
            guard type.rawValue == rawType else { throw .unknownFrameType(Int(rawType)) }
            let limit = switch type {
            case .hello, .handshake: maximumHandshakeSize
            case .header, .goodbye: maximumHeaderSize
            case .chunk: maximumChunkFrameSize
            case .pairing: maximumPairingSize
            }
            guard length <= limit else { throw .messageTooLarge }
        }
    }

    /// The first frame each side sends.
    public struct Hello: Codable, Sendable, Hashable {
        /// Always `"communicate"`. Lets a receiver reject connections from other protocols.
        public var protocolName = "communicate"
        /// The sender's protocol version.
        public var version = WireProtocol.version

        /// Creates a hello for this library's protocol version.
        public init() {}
    }

    /// What each side says about itself inside the handshake, encrypted.
    struct Introduction: Codable, Sendable {
        /// The sender's name, such as the device name.
        var name: String
    }

    /// The frame that starts a message.
    public struct MessageHeader: Codable, Sendable, Hashable {
        /// Numbers the sender's messages on this connection. Chunks of the message carry it.
        public var id: UInt32
        /// A uniform type identifier, such as `public.png`.
        public var contentType: String
        /// A name for the content, such as a file name.
        public var name: String?
        /// App-defined key-value pairs. `nil` when the message has none, so the key is
        /// left out of the JSON.
        public var metadata: [String: String]?
        /// The number of content bytes that follow in chunks.
        public var length: Int

        /// Creates the header for `message`, sent with the given ID.
        public init(id: UInt32, message: Message) {
            self.id = id
            contentType = message.contentType.identifier
            name = message.name
            metadata = message.metadata.isEmpty ? nil : message.metadata
            length = message.content.count
        }
    }

    // MARK: Frames

    /// The frames that send `message` with the given ID, in order: one header and then as
    /// many chunks as the content needs.
    public static func frames(for message: Message, id: UInt32) throws -> [(type: FrameType, value: Data)] {
        [(.header, try headerFrame(for: message, id: id))] + chunkFrames(for: message.content, id: id).map { (.chunk, $0) }
    }

    static func headerFrame(for message: Message, id: UInt32) throws -> Data {
        try makeEncoder().encode(MessageHeader(id: id, message: message))
    }

    /// The chunk frames for `content`, made one at a time as the sequence is iterated.
    static func chunkFrames(for content: Data, id: UInt32) -> some Sequence<Data> {
        stride(from: content.startIndex, to: content.endIndex, by: chunkSize).lazy.map { offset in
            let end = min(offset + chunkSize, content.endIndex)
            var chunk = Data(capacity: 4 + end - offset)
            withUnsafeBytes(of: id.bigEndian) { chunk.append(contentsOf: $0) }
            chunk.append(content[offset..<end])
            return chunk
        }
    }

    static func encodeHello(_ hello: Hello) throws -> Data {
        try makeEncoder().encode(hello)
    }

    /// Checks that a hello comes from the same version of this protocol.
    static func checkHello(_ data: Data) throws(ProtocolError) {
        guard let hello = try? JSONDecoder().decode(Hello.self, from: data) else {
            throw .malformedFrame
        }
        guard hello.protocolName == "communicate" else {
            throw .notCommunicate
        }
        guard hello.version == version else {
            throw .unsupportedVersion(hello.version)
        }
    }
}

/// Reassembles messages from header and chunk frames.
///
/// ``Connection`` uses one per connection. It is a separate type so it can be tested without
/// a network.
public struct MessageAssembler: Sendable {
    /// The state of a message that has started to arrive.
    public struct Transfer: Sendable, Hashable, Identifiable {
        /// The message's ID, from its header.
        public var id: UInt32
        /// The type of the content that is arriving.
        public var contentType: UTType
        /// The name from the message's header, such as a file name.
        public var name: String?
        /// The number of content bytes received so far.
        public var receivedBytes: Int
        /// The number of content bytes the message has in all.
        public var totalBytes: Int

        /// The fraction received, from 0 to 1.
        public var fractionCompleted: Double {
            totalBytes == 0 ? 1 : Double(receivedBytes) / Double(totalBytes)
        }
    }

    /// The largest message content this side accepts.
    public var maximumContentLength: Int

    private var pending: [UInt32: (header: WireProtocol.MessageHeader, content: Data)] = [:]

    /// Creates an assembler that accepts messages of up to `maximumContentLength` bytes.
    /// The default is 4 GiB.
    public init(maximumContentLength: Int = 4 << 30) {
        self.maximumContentLength = maximumContentLength
    }

    /// The result of adding a frame.
    public enum Event: Sendable {
        /// More of a message arrived, but not all of it.
        case progress(Transfer)
        /// A message is complete.
        case message(Message)
    }

    /// Adds a header or chunk frame and returns what it changed.
    public mutating func add(type: WireProtocol.FrameType, value: Data) throws(ProtocolError) -> Event {
        switch type {
        case .hello:
            throw .unexpectedHello
        case .goodbye, .handshake, .pairing:
            throw .malformedFrame
        case .header:
            guard value.count <= WireProtocol.maximumHeaderSize,
                  let header = try? JSONDecoder().decode(WireProtocol.MessageHeader.self, from: value) else {
                throw .malformedFrame
            }
            guard header.length >= 0, header.length <= maximumContentLength else {
                throw .messageTooLarge
            }
            guard pending[header.id] == nil else {
                throw .duplicateMessageID(header.id)
            }
            // Reserve one chunk's worth. The rest is allocated as content arrives, so a header
            // alone cannot make this side use much memory.
            pending[header.id] = (header, Data(capacity: min(header.length, WireProtocol.chunkSize)))
            return try completeIfDone(header.id)
        case .chunk:
            guard value.count >= 4 else { throw .malformedFrame }
            let id = value.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            guard let remaining = pending[id].map({ $0.header.length - $0.content.count }) else {
                throw .chunkWithoutHeader(id)
            }
            guard value.count - 4 <= remaining else { throw .malformedFrame }
            // Append in place. Taking the content out of the dictionary and putting it back
            // would copy everything received so far for every chunk.
            pending[id]?.content.append(value.dropFirst(4))
            return try completeIfDone(id)
        }
    }

    private mutating func completeIfDone(_ id: UInt32) throws(ProtocolError) -> Event {
        guard let (header, content) = pending[id] else { throw .chunkWithoutHeader(id) }
        let contentType = UTType(header.contentType) ?? UTType(importedAs: header.contentType)
        guard content.count == header.length else {
            return .progress(Transfer(
                id: id,
                contentType: contentType,
                name: header.name,
                receivedBytes: content.count,
                totalBytes: header.length
            ))
        }
        pending[id] = nil
        return .message(Message(
            contentType: contentType,
            content: content,
            name: header.name,
            metadata: header.metadata ?? [:]
        ))
    }
}

/// The other side broke the Communicate protocol.
///
/// A connection that throws one of these errors cannot be used again.
public enum ProtocolError: Error, Sendable, Equatable, LocalizedError {
    /// The hello's protocol name was not `"communicate"`.
    case notCommunicate
    /// The other side speaks a protocol version this library does not support.
    case unsupportedVersion(Int)
    /// The first frame was not a hello.
    case missingHello
    /// A second hello arrived.
    case unexpectedHello
    /// A frame's type byte was not one of ``WireProtocol/FrameType``.
    case unknownFrameType(Int)
    /// A frame's value could not be decoded, or a message's chunks carried more bytes than
    /// its header said.
    case malformedFrame
    /// A header asked for more content than this side accepts, or a frame was too large. See
    /// ``Communicator/maximumMessageSize``.
    case messageTooLarge
    /// A header used the ID of a message that had not finished arriving.
    case duplicateMessageID(UInt32)
    /// A chunk arrived for an ID that had no header.
    case chunkWithoutHeader(UInt32)
    /// The other side's stream ended before it said goodbye.
    case endedWithoutGoodbye
    /// The other side asked to pair when this side was waiting for messages. One app uses
    /// ``PairingHost`` or ``Connection/pair(using:code:)`` and the other doesn't.
    case unexpectedPairing
    /// Something that arrived could not be decrypted. It was changed on the way, or it was
    /// encrypted with other keys.
    case decryptionFailed
    /// The other side didn't finish the handshake in time.
    case handshakeTimedOut

    public var errorDescription: String? {
        switch self {
        case .notCommunicate: "The other device is not running Communicate."
        case .unsupportedVersion(let version): "The other device uses Communicate protocol version \(version), but this device uses version \(WireProtocol.version)."
        case .missingHello: "The other device did not introduce itself."
        case .unexpectedHello: "The other device introduced itself twice."
        case .unknownFrameType(let type): "The other device sent a frame of unknown type \(type)."
        case .malformedFrame: "The other device sent a frame that could not be read."
        case .messageTooLarge: "The other device tried to send a message that is too large."
        case .duplicateMessageID(let id): "The other device reused message number \(id) before finishing it."
        case .chunkWithoutHeader(let id): "The other device sent content for message \(id) before starting it."
        case .endedWithoutGoodbye: "The connection ended without the other device saying goodbye."
        case .unexpectedPairing: "The other device asked to pair, but this device wasn’t expecting it."
        case .decryptionFailed: "The connection was closed because something changed the encrypted data on its way here."
        case .handshakeTimedOut: "The other device didn’t answer in time."
        }
    }
}
