import Foundation
import Testing
@testable import Communicate

/// Checks that the Swift package and the .NET library in `windows` talk to each other.
///
/// Runs only when `COMMUNICATE_DOTNET_CHAT` is the path of the built .NET sample,
/// `communicate-chat.dll`. `scripts/test-interop.sh` builds the sample and sets it.
@Suite(
    "Interoperability with .NET",
    .enabled(if: ProcessInfo.processInfo.environment["COMMUNICATE_DOTNET_CHAT"] != nil),
    .timeLimit(.minutes(1))
)
struct DotNetInteropTests {
    private var samplePath: String {
        ProcessInfo.processInfo.environment["COMMUNICATE_DOTNET_CHAT"]!
    }

    /// Starts the .NET sample with `arguments` and returns it with its standard output lines.
    private func runSample(_ arguments: [String]) throws -> (Process, AsyncLineSequence<FileHandle.AsyncBytes>) {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["dotnet", samplePath] + arguments
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        return (process, output.fileHandleForReading.bytes.lines)
    }

    @Test("A Swift client sends messages to a .NET server and gets them back")
    func swiftClient() async throws {
        let (process, lines) = try runSample(["echo", "--no-bonjour"])
        defer { process.terminate() }

        var port: UInt16?
        for try await line in lines where line.hasPrefix("Listening on port ") {
            port = UInt16(line.split(separator: " ")[3])
            break
        }
        let connection = Connection(host: "127.0.0.1", port: try #require(port), localName: "Swift")

        let large = Data((0..<1_000_000).map { UInt8(truncatingIfNeeded: $0 * 7) })
        let sent: [Message] = [
            .text("Hello from Swift"),
            .image(large, contentType: .jpeg, name: "photo.jpg"),
            Message(contentType: .json, content: Data(#"{"a":[1,2]}"#.utf8), metadata: ["k": "v"]),
        ]
        async let received: [Message] = {
            var messages: [Message] = []
            for _ in sent {
                messages.append(try #require(await connection.receive()))
            }
            return messages
        }()
        for message in sent {
            try await connection.send(message)
        }

        let echoes = try await received
        #expect(echoes.map(\.content) == sent.map(\.content))
        #expect(echoes.map(\.contentType) == sent.map(\.contentType))
        #expect(echoes.map(\.name) == sent.map(\.name))
        #expect(echoes.map { $0.metadata["k"] } == [nil, nil, "v"])
        #expect(echoes.allSatisfy { $0.metadata["echo"] == "true" })
        #expect(connection.peer?.name.isEmpty == false)

        await connection.close()
        #expect(try await connection.receive() == nil)
    }

    @Test("A .NET client sends messages to a Swift server and gets them back")
    func dotNetClient() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "communicate-\(UUID()).png")
        try Data(repeating: 0xAB, count: 600_000).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        try await withThrowingTaskGroup { group in
            let port = try await startServer(name: "Swift Echo", in: &group) { connection in
                for try await message in connection.messages {
                    var echo = message
                    echo.metadata["echo"] = "true"
                    try await connection.send(echo)
                }
                await connection.close()
            }

            let (process, lines) = try runSample(["send", "127.0.0.1", "\(port)", "--text", "Hello from .NET", "--file", file.path])
            var output: [String] = []
            for try await line in lines {
                output.append(line)
            }
            process.waitUntilExit()

            #expect(process.terminationStatus == 0)
            #expect(output == [
                "Swift Echo: Hello from .NET echo=true",
                "Swift Echo: public.png 600000 bytes \(file.lastPathComponent) echo=true",
                "Swift Echo said goodbye.",
            ])
            group.cancelAll()
        }
    }
}
