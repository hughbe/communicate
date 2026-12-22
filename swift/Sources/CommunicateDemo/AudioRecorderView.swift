import AVFoundation
import Communicate
import SwiftUI

/// Records sound as soon as it appears, until the user sends or cancels it.
struct AudioRecorderView: View {
    let send: (Message) -> Void
    let fail: (any Error) -> Void
    @State private var recorder = AudioRecorder()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 20) {
            Label("Recording", systemImage: "mic.fill")
                .font(.headline)
                .foregroundStyle(.red)
            if let start = recorder.startedAt {
                Text(start, style: .timer)
                    .font(.largeTitle.monospacedDigit())
            } else {
                ProgressView()
            }
            HStack(spacing: 20) {
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Send") {
                    do { send(try recorder.finish()) } catch { fail(error) }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(recorder.startedAt == nil)
            }
        }
        .padding(30)
        .frame(minWidth: 260)
        .presentationDetents([.height(240)])
        .task {
            do {
                try await recorder.start()
            } catch {
                fail(error)
                dismiss()
            }
        }
        .onDisappear { recorder.cancel() }
    }
}

@Observable
@MainActor
final class AudioRecorder {
    private(set) var startedAt: Date?
    private var recorder: AVAudioRecorder?
    private var isCancelled = false

    func start() async throws {
        guard await AVAudioApplication.requestRecordPermission() else { throw CaptureError.microphoneNotAllowed }
        // The user may have cancelled while the system asked for permission.
        guard !isCancelled else { return }
        #if os(iOS)
        try AVAudioSession.sharedInstance().setCategory(.playAndRecord, options: .defaultToSpeaker)
        try AVAudioSession.sharedInstance().setActive(true)
        #endif
        let recorder = try AVAudioRecorder(url: .temporaryDirectory.appending(path: "\(UUID().uuidString).m4a"), settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
        ])
        guard recorder.record() else { throw CaptureError.recordingFailed }
        self.recorder = recorder
        startedAt = .now
    }

    /// Stops and returns the recording.
    func finish() throws -> Message {
        guard let recorder else { throw CaptureError.recordingFailed }
        recorder.stop()
        let file = try Message.file(at: recorder.url)
        cancel()
        return Message(contentType: file.contentType, content: file.content, name: "Recording.m4a")
    }

    /// Stops and deletes the recording.
    func cancel() {
        isCancelled = true
        guard let recorder else { return }
        self.recorder = nil
        startedAt = nil
        recorder.stop()
        recorder.deleteRecording()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}

enum CaptureError: LocalizedError {
    case cameraNotAllowed
    case microphoneNotAllowed
    case noCamera
    case needsApp
    case recordingFailed

    var errorDescription: String? {
        switch self {
        case .cameraNotAllowed: "Allow this app to use the camera in Settings, under Privacy & Security."
        case .microphoneNotAllowed: "Allow this app to use the microphone in Settings, under Privacy & Security."
        case .noCamera: "This device has no camera that the app can use."
        case .needsApp: "The camera and microphone work only in the app that Xcode builds from swift/Demo/CommunicateDemo.xcodeproj, and not with “swift run”."
        case .recordingFailed: "The recording didn’t work."
        }
    }

    /// Whether the app says why it uses the camera and microphone. The system quits an app that asks
    /// for them without doing that, and a program that `swift run` starts has nowhere to say it.
    static var canCapture: Bool {
        Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") != nil
            && Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil
    }
}
