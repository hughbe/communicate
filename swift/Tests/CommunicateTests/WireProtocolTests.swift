import Foundation
import Network
import Testing
import UniformTypeIdentifiers
@testable import Communicate

@Suite("Wire protocol", .timeLimit(.minutes(1)))
struct WireProtocolTests {
    @Test("A connection writes exactly the documented bytes")
    func pinnedBytes() async throws {
        let vectors = try EncryptionVectors.load()
        let expected = Data(hex: vectors.session.initiatorStream)
        let captured = Log<Data>()
        try await withThrowingTaskGroup { group in
            let port = try await startRawServer(in: &group) { channel in
                try await channel.send(Data(hex: vectors.session.responderStream))
                captured.append(try await channel.receive(exactly: expected.count).content)
            }
            let connection = Connection(
                NetworkConnection(to: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!)) { WireProtocol.stack() },
                role: .initiator,
                localName: "A",
                identity: try DeviceIdentity(secretRepresentation: Data(hex: vectors.handshake.initiatorIdentity)),
                maximumMessageSize: 1000,
                ephemeral: try .init(x963Representation: Data(hex: vectors.handshake.initiatorEphemeral)),
                kem: vectors.handshake.kem.fixed
            )
            #expect(try await connection.opened().name == "B")
            try await connection.send(.text("Hi"))
            await connection.close()
            while captured.values.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            group.cancelAll()
        }
        #expect(captured.values.first == expected)
    }

    @Test("Large content is split into chunks of at most chunkSize bytes")
    func chunking() throws {
        let content = Data(count: WireProtocol.chunkSize * 2 + 10)
        let frames = try WireProtocol.frames(for: .data(content), id: 7)
        #expect(frames.map(\.type) == [.header, .chunk, .chunk, .chunk])
        #expect(frames.dropFirst().map { $0.value.count - 4 } == [WireProtocol.chunkSize, WireProtocol.chunkSize, 10])
        #expect(frames.dropFirst().allSatisfy { $0.value.prefix(4) == Data([0, 0, 0, 7]) })
    }

    @Test("The assembler rebuilds interleaved messages and reports progress")
    func interleaving() throws {
        let big = Message.data(Data((0..<(WireProtocol.chunkSize + 100)).map { UInt8(truncatingIfNeeded: $0) }), name: "big.bin")
        let small = Message(contentType: .json, content: Data("{}".utf8), metadata: ["k": "v"])
        let bigFrames = try WireProtocol.frames(for: big, id: 1)
        let smallFrames = try WireProtocol.frames(for: small, id: 2)

        var assembler = MessageAssembler()
        var messages: [Message] = []
        var progress: [Double] = []
        for frame in [bigFrames[0], bigFrames[1], smallFrames[0], smallFrames[1], bigFrames[2]] {
            let (message, transfer) = try assembler.add(type: frame.type, value: frame.value)
            progress.append(transfer.fractionCompleted)
            if let message { messages.append(message) }
        }
        #expect(messages == [small, big])
        #expect(progress == [0, Double(WireProtocol.chunkSize) / Double(big.content.count), 0, 1, 1])
    }

    @Test("An empty message arrives as soon as its header does")
    func emptyMessage() throws {
        var assembler = MessageAssembler()
        let header = try WireProtocol.headerFrame(for: .text(""), id: 1)
        let (message, transfer) = try assembler.add(type: .header, value: header)
        #expect(message?.text == "")
        #expect(transfer.fractionCompleted == 1)
    }

    @Test("The assembler rejects broken streams")
    func errors() throws {
        var assembler = MessageAssembler(maximumContentLength: 10)
        #expect(throws: ProtocolError.chunkWithoutHeader(9)) {
            try assembler.add(type: .chunk, value: Data([0, 0, 0, 9, 1]))
        }
        #expect(throws: ProtocolError.messageTooLarge) {
            try assembler.add(type: .header, value: WireProtocol.headerFrame(for: .data(Data(count: 11)), id: 1))
        }
        _ = try assembler.add(type: .header, value: WireProtocol.headerFrame(for: .data(Data(count: 2)), id: 2))
        #expect(throws: ProtocolError.duplicateMessageID(2)) {
            try assembler.add(type: .header, value: WireProtocol.headerFrame(for: .data(Data(count: 2)), id: 2))
        }
        #expect(throws: ProtocolError.unexpectedHello) {
            try assembler.add(type: .hello, value: Data())
        }
    }

    @Test("Hellos from other protocols and versions are rejected")
    func helloValidation() throws {
        #expect(throws: ProtocolError.notCommunicate) {
            try WireProtocol.checkHello(Data(#"{"protocolName":"other","version":1}"#.utf8))
        }
        #expect(throws: ProtocolError.unsupportedVersion(2)) {
            try WireProtocol.checkHello(Data(#"{"protocolName":"communicate","version":2}"#.utf8))
        }
        #expect(throws: ProtocolError.malformedFrame) {
            try WireProtocol.checkHello(Data("nope".utf8))
        }
    }
}

@Suite("Messages")
struct MessageTests {
    struct Point: Codable, Equatable {
        var x: Int
        var y: Int
    }

    @Test("Helpers set the content type")
    func contentTypes() throws {
        #expect(Message.text("a").contentType == .utf8PlainText)
        #expect(try Message.json(Point(x: 1, y: 2)).contentType == .json)
        #expect(try Message.json(Point(x: 1, y: 2)).decode(Point.self) == Point(x: 1, y: 2))
        #expect(Message.image(Data()).isImage)
        #expect(Message.data(Data()).text == nil)
    }

    @Test("A file message takes its type and name from the file")
    func file() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "communicate-\(UUID()).txt")
        try Data("contents".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let message = try Message.file(at: url)
        #expect(message.contentType == .plainText)
        #expect(message.name == url.lastPathComponent)
        #expect(message.text == "contents")
    }

    @Test("File names can't lead out of a folder", arguments: [
        ("Holiday photo.jpg", "Holiday photo.jpg"),
        ("../../evil.txt", "evil.txt"),
        ("C:\\Windows\\evil.dll", "evil.dll"),
        ("folder/\u{308}evil.txt", "\u{308}evil.txt"),
        ("what?\r\n<1>.txt", "what----1-.txt"),
        ("file.txt:stream", "file.txt-stream"),
        ("CON.txt", "_CON.txt"),
        ("Console.txt", "Console.txt"),
        (" name. . ", "name"),
        ("..", nil),
        ("folder/", nil),
        (nil, nil),
    ] as [(String?, String?)])
    func fileName(name: String?, fileName: String?) {
        #expect(Message.data(Data(), name: name).fileName == fileName)
    }

    @Test("Transferable values convert in both directions")
    func transferable() async throws {
        let message = try await Message.transferable("hello", as: .utf8PlainText)
        #expect(try await message.value(as: String.self) == "hello")
    }

    @Test("Service types accept bare names and full Bonjour types")
    func serviceTypes() {
        #expect(ServiceType("ClickBoard").bonjourType == "_ClickBoard._tcp")
        #expect(ServiceType("_ClickBoard._tcp.").bonjourType == "_ClickBoard._tcp")
        #expect(ServiceType("_ClickBoard._tcp.local.").name == "ClickBoard")
    }
}
