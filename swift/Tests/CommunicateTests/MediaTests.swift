import AVFoundation
import CoreTransferable
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Communicate
@testable import CommunicateUI

/// Checks that photos, videos and recordings are read, sent and played in their own formats.
@Suite("Media", .timeLimit(.minutes(1)))
struct MediaTests {
    /// Loads `file` in the way the photo picker provides it, as a file of one type and nothing else.
    private func pick(_ file: URL, as type: UTType) async throws -> Message {
        let provider = NSItemProvider()
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { completion in
            completion(file, false, nil)
            return nil
        }
        return try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: PickedMedia.self) { continuation.resume(with: $0.map(\.message)) }
        }
    }

    private func temporaryFile(_ name: String) throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: name)
    }

    private func writeImage(to url: URL, as type: UTType) throws {
        let context = try #require(CGContext(
            data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
    }

    private func writeTone(to url: URL, seconds: Double) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
        ])
        let frames = AVAudioFrameCount(44_100 * seconds)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        // Silence is enough, and doesn't make a noise when the tests run.
        try file.write(from: buffer)
    }

    @Test("A picked photo keeps its format, name and bytes", arguments: [
        (UTType.jpeg, "IMG_1.jpeg"), (.heic, "IMG_2.heic"), (.png, "Screenshot.png"),
    ])
    func photo(type: UTType, name: String) async throws {
        let file = try temporaryFile(name)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try writeImage(to: file, as: type)
        let message = try await pick(file, as: type)
        #expect(message.contentType == type)
        #expect(message.isImage)
        #expect(message.name?.hasSuffix(".\(file.pathExtension)") == true)
        #expect(message.content == (try Data(contentsOf: file)))
    }

    @Test("A picked video is read as a video")
    func video() async throws {
        let file = try temporaryFile("Clip.mov")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try Data(repeating: 7, count: 100_000).write(to: file)
        let message = try await pick(file, as: .quickTimeMovie)
        #expect(message.isVideo)
        #expect(!message.isAudio)
        #expect(message.content.count == 100_000)
    }

    @Test("An item that is neither a photo nor a video is refused")
    func other() async throws {
        let file = try temporaryFile("Notes.txt")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try Data("Hi".utf8).write(to: file)
        await #expect(throws: (any Error).self) { try await pick(file, as: .plainText) }
    }

    @MainActor
    @Test("A recording is audio, can be played, and reports its length")
    func recording() throws {
        let file = try temporaryFile("Recording.m4a")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try writeTone(to: file, seconds: 2)
        let message = try Message.file(at: file)
        #expect(message.isAudio)
        #expect(!message.isVideo)
        #expect(message.contentType.identifier == "com.apple.m4a-audio")
        let playback = try #require(AudioPlayback(message))
        #expect(abs(playback.duration - 2) < 0.2)
    }

    @MainActor
    @Test("Content that isn't sound can't be played")
    func brokenRecording() {
        #expect(AudioPlayback(Message(contentType: .mpeg4Audio, content: Data("not sound".utf8))) == nil)
    }

    @MainActor
    @Test("A received video's temporary file is deleted with its player")
    func videoFile() async throws {
        let message = Message(contentType: .quickTimeMovie, content: Data(repeating: 1, count: 1000), name: "Clip.mov")
        var file = await VideoFile(message)
        let url = try #require(file?.url)
        #expect(url.pathExtension == "mov")
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(file?.picture == nil)
        file = nil
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
