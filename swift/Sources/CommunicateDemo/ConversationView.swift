import AVFoundation
import Communicate
import CommunicateUI
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The messages this device sent and received, with a field to send more to every connected device.
struct ConversationView: View {
    let session: CommunicationSession
    @State private var draft = ""
    @State private var isImportingFile = false
    @State private var isPickingPhoto = false
    @State private var photo: PhotosPickerItem?
    @State private var isShowingCamera = false
    @State private var isRecordingAudio = false
    /// How many attachments are being read or sent.
    @State private var sendingCount = 0

    var body: some View {
        messages
            .safeAreaInset(edge: .bottom, spacing: 0) { composer }
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .fileImporter(isPresented: $isImportingFile, allowedContentTypes: [.item]) { result in
                switch result {
                case .success(let url): sendFile(at: url)
                case .failure(let error): show(error)
                }
            }
            .photosPicker(isPresented: $isPickingPhoto, selection: $photo, matching: .any(of: [.images, .videos]))
            .onChange(of: photo) {
                guard let item = photo else { return }
                photo = nil
                sendAttachment { try await .picked(item) }
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $isShowingCamera) { camera.ignoresSafeArea() }
            #else
            .sheet(isPresented: $isShowingCamera) { camera }
            #endif
            .sheet(isPresented: $isRecordingAudio) {
                AudioRecorderView { message in sendAttachment { message } } fail: { show($0) }
            }
    }

    private var camera: some View {
        CameraView { message in sendAttachment { message } } fail: { show($0) }
    }

    private func openCamera() async {
        guard CaptureError.canCapture else { return show(CaptureError.needsApp) }
        // Without permission the system's camera opens, but shows nothing and takes no pictures.
        guard await AVCaptureDevice.requestAccess(for: .video) else { return show(CaptureError.cameraNotAllowed) }
        isShowingCamera = true
    }

    private func show(_ error: any Error) {
        session.lastError = error.localizedDescription
    }

    private var title: String {
        switch session.connections.count {
        case 0: session.reconnections.isEmpty ? "Not Connected" : "Reconnecting…"
        case 1: session.connections[0].peer?.displayName ?? "Connected"
        case let count: "\(count) Connected"
        }
    }

    /// The messages and events, oldest first.
    private var rows: [Row] {
        (session.log.map(Row.message) + session.events.map(Row.event)).sorted { $0.date < $1.date }
    }

    private var messages: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(rows) { row in
                    switch row {
                    case .message(let entry): MessageRow(entry: entry)
                    case .event(let event): EventRow(event: event)
                    }
                }
                if sendingCount > 0 {
                    ProgressView("Sending")
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                ForEach(session.connections) { connection in
                    if let transfer = session.transfers[connection.id] {
                        ProgressView("Receiving", value: transfer.fractionCompleted)
                    }
                }
            }
            .padding()
        }
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        .overlay {
            if rows.isEmpty {
                ContentUnavailableView(
                    "No Messages",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text(session.connections.isEmpty && session.reconnections.isEmpty
                                      ? "Connect to a device to send it text, photos, videos, recordings and files."
                                      : "Send text, or attach a photo, video, recording or file.")
                )
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            urls.forEach(sendFile)
            return !urls.isEmpty
        }
    }

    private var composer: some View {
        HStack {
            Menu("Attach", systemImage: "paperclip") {
                Button("Photo or Video", systemImage: "photo") { isPickingPhoto = true }
                Button("Camera", systemImage: "camera") {
                    Task { await openCamera() }
                }
                .disabled(!CameraView.isAvailable)
                Button("Record Audio", systemImage: "mic") {
                    CaptureError.canCapture ? isRecordingAudio = true : show(CaptureError.needsApp)
                }
                Button("File", systemImage: "doc") { isImportingFile = true }
            }
            .labelStyle(.iconOnly)
            .fixedSize()
            TextField("Message", text: $draft)
                .textFieldStyle(.roundedBorder)
                .submitLabel(.send)
                .onSubmit(sendDraft)
            Button("Send", action: sendDraft)
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedDraft.isEmpty)
        }
        .disabled(session.connections.isEmpty)
        .padding()
        .background(.bar)
    }

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sendDraft() {
        let text = trimmedDraft
        guard !text.isEmpty else { return }
        draft = ""
        Task { await session.send(.text(text)) }
    }

    /// Sends what `load` returns, and shows that it's happening, because a video can take a while.
    private func sendAttachment(_ load: @escaping () async throws -> Message) {
        sendingCount += 1
        Task {
            do { await session.send(try await load()) } catch { show(error) }
            sendingCount -= 1
        }
    }

    private func sendFile(at url: URL) {
        sendAttachment {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            return try .file(at: url)
        }
    }
}

/// A line in the conversation.
private enum Row: Identifiable {
    case message(CommunicationSession.Entry)
    case event(CommunicationSession.Event)

    var id: UUID {
        switch self {
        case .message(let entry): entry.id
        case .event(let event): event.id
        }
    }

    var date: Date {
        switch self {
        case .message(let entry): entry.date
        case .event(let event): event.date
        }
    }
}

private struct MessageRow: View {
    let entry: CommunicationSession.Entry

    var body: some View {
        HStack {
            if entry.direction == .sent { Spacer(minLength: 60) }
            MessageContentView(message: entry.message)
                .padding(10)
                .background(
                    entry.direction == .sent ? AnyShapeStyle(.tint.opacity(0.2)) : AnyShapeStyle(.quaternary),
                    in: .rect(cornerRadius: 12)
                )
            if entry.direction == .received { Spacer(minLength: 60) }
        }
    }
}

/// Says that a device connected or disconnected.
private struct EventRow: View {
    let event: CommunicationSession.Event

    var body: some View {
        Text("\(text) \(Text(event.date, format: .dateTime.hour().minute()))")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
    }

    private var text: String {
        let name = event.device.displayName
        return switch event.kind {
        case .connected: "Connected to \(name)."
        case .disconnected: "You disconnected from \(name)."
        case .disconnectedByOtherDevice: "\(name) disconnected."
        case .dropped: "The connection to \(name) was lost."
        case .reconnected: "Connected to \(name) again."
        }
    }
}
