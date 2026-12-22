import AVFoundation
import Communicate
import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
/// The system's camera, for a photo or a video.
struct CameraView: UIViewControllerRepresentable {
    let send: (Message) -> Void
    let fail: (any Error) -> Void
    @Environment(\.dismiss) private var dismiss

    static var isAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier, UTType.movie.identifier]
        picker.videoQuality = .typeHigh
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let view: CameraView

        init(_ view: CameraView) { self.view = view }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let url = info[.mediaURL] as? URL {
                do {
                    let file = try Message.file(at: url)
                    view.send(Message(contentType: file.contentType, content: file.content, name: "Video.\(url.pathExtension.lowercased())"))
                    try? FileManager.default.removeItem(at: url)
                } catch {
                    view.fail(error)
                }
            } else if let data = (info[.originalImage] as? UIImage)?.jpegData(compressionQuality: 0.9) {
                view.send(.image(data, contentType: .jpeg, name: "Photo.jpg"))
            } else {
                view.fail(CaptureError.recordingFailed)
            }
            view.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { view.dismiss() }
    }
}
#elseif os(macOS)
/// Shows the Mac's camera, and takes a photo or records a video.
struct CameraView: View {
    let send: (Message) -> Void
    let fail: (any Error) -> Void
    @State private var camera = Camera()
    @State private var isReady = false
    @State private var isBusy = false
    @State private var recordingStart: Date?
    @Environment(\.dismiss) private var dismiss

    static var isAvailable: Bool { true }

    var body: some View {
        VStack(spacing: 16) {
            CameraPreview(session: camera.session)
                .frame(width: 560, height: 350)
                .background(.black)
                .clipShape(.rect(cornerRadius: 10))
                .overlay { if !isReady { ProgressView() } }
                .overlay(alignment: .top) {
                    if let recordingStart {
                        Label { Text(recordingStart, style: .timer).monospacedDigit() } icon: { Image(systemName: "record.circle") }
                            .padding(8)
                            .background(.red, in: .capsule)
                            .foregroundStyle(.white)
                            .padding(10)
                    }
                }
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if recordingStart == nil {
                    Button("Record Video", systemImage: "video") { startRecording() }
                    Button("Take Photo", systemImage: "camera") {
                        finish { .image(try await camera.takePhoto(), contentType: .jpeg, name: "Photo.jpg") }
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("Stop and Send", systemImage: "stop.fill") {
                        finish { try await camera.stopRecording() }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .disabled(!isReady || isBusy)
        }
        .padding()
        .task {
            do {
                try await camera.start()
                isReady = true
            } catch {
                fail(error)
                dismiss()
            }
        }
        .onDisappear { camera.stop() }
    }

    private func startRecording() {
        camera.startRecording()
        recordingStart = .now
    }

    private func finish(_ capture: @escaping () async throws -> Message) {
        isBusy = true
        Task {
            do { send(try await capture()) } catch { fail(error) }
            dismiss()
        }
    }
}

private struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.layer = AVCaptureVideoPreviewLayer(session: session)
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

/// Runs the camera. Everything except `session` is used only on `queue`, because starting and stopping
/// a session blocks.
final class Camera: NSObject, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "Camera")
    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private var photo: CheckedContinuation<Data, any Error>?
    private var movie: CheckedContinuation<Message, any Error>?
    /// How the recording ended, if that was before `stopRecording`.
    private var endedRecording: Result<Message, any Error>?
    private var isStopped = false

    func start() async throws {
        guard await AVCaptureDevice.requestAccess(for: .video) else { throw CaptureError.cameraNotAllowed }
        // Without the microphone, videos are silent.
        let hasMicrophone = await AVCaptureDevice.requestAccess(for: .audio)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { continuation.resume(with: Result { try self.open(withMicrophone: hasMicrophone) }) }
        }
    }

    private func open(withMicrophone: Bool) throws {
        guard !isStopped else { return }
        guard let camera = AVCaptureDevice.default(for: .video) else { throw CaptureError.noCamera }
        session.beginConfiguration()
        defer { session.startRunning() }
        defer { session.commitConfiguration() }
        session.sessionPreset = .high
        let input = try AVCaptureDeviceInput(device: camera)
        guard session.canAddInput(input) else { throw CaptureError.noCamera }
        session.addInput(input)
        if withMicrophone, let microphone = AVCaptureDevice.default(for: .audio),
           let input = try? AVCaptureDeviceInput(device: microphone), session.canAddInput(input) {
            session.addInput(input)
        }
        for output in [photoOutput, movieOutput] as [AVCaptureOutput] where session.canAddOutput(output) {
            session.addOutput(output)
        }
    }

    func takePhoto() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard self.session.isRunning, self.photo == nil, self.photoOutput.connection(with: .video) != nil else {
                    return continuation.resume(throwing: CaptureError.recordingFailed)
                }
                self.photo = continuation
                self.photoOutput.capturePhoto(with: AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg]), delegate: self)
            }
        }
    }

    func startRecording() {
        queue.async {
            guard self.movieOutput.connection(with: .video) != nil else {
                self.endedRecording = .failure(CaptureError.recordingFailed)
                return
            }
            self.movieOutput.startRecording(to: .temporaryDirectory.appending(path: "\(UUID().uuidString).mov"), recordingDelegate: self)
        }
    }

    func stopRecording() async throws -> Message {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if let ended = self.endedRecording { return continuation.resume(with: ended) }
                self.movie = continuation
                self.movieOutput.stopRecording()
            }
        }
    }

    func stop() {
        queue.async {
            self.isStopped = true
            self.session.stopRunning()
        }
    }
}

extension Camera: AVCapturePhotoCaptureDelegate, AVCaptureFileOutputRecordingDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: (any Error)?) {
        let result = Result { () throws -> Data in
            if let error { throw error }
            guard let data = photo.fileDataRepresentation() else { throw CaptureError.recordingFailed }
            return data
        }
        queue.async {
            self.photo?.resume(with: result)
            self.photo = nil
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL, from connections: [AVCaptureConnection], error: (any Error)?) {
        let result = Result { () throws -> Message in
            defer { try? FileManager.default.removeItem(at: url) }
            // The file can be fine even with an error, for example when the disk is full.
            if let error, (error as NSError).userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool != true { throw error }
            let file = try Message.file(at: url)
            return Message(contentType: file.contentType, content: file.content, name: "Video.mov")
        }
        queue.async {
            if let movie = self.movie { movie.resume(with: result) } else { self.endedRecording = result }
            self.movie = nil
        }
    }
}
#endif
