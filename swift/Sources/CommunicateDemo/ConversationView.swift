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

    var body: some View {
        messages
            .safeAreaInset(edge: .bottom, spacing: 0) { composer }
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .fileImporter(isPresented: $isImportingFile, allowedContentTypes: [.item]) { result in
                switch result {
                case .success(let url): Task { await sendFile(at: url) }
                case .failure(let error): session.lastError = error.localizedDescription
                }
            }
            .photosPicker(isPresented: $isPickingPhoto, selection: $photo, matching: .images)
            .onChange(of: photo) {
                guard let item = photo else { return }
                photo = nil
                Task { await sendPhoto(item) }
            }
    }

    private var title: String {
        switch session.connections.count {
        case 0: "Not Connected"
        case 1: session.connections[0].peer?.displayName ?? "Connected"
        case let count: "\(count) Connected"
        }
    }

    private var messages: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(session.log) { entry in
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
            if session.log.isEmpty {
                ContentUnavailableView(
                    "No Messages",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text(session.connections.isEmpty
                                      ? "Connect to a device to send it text, photos and files."
                                      : "Send text, or attach a photo or file.")
                )
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            Task {
                for url in urls { await sendFile(at: url) }
            }
            return !urls.isEmpty
        }
    }

    private var composer: some View {
        HStack {
            Menu("Attach", systemImage: "paperclip") {
                Button("Photo", systemImage: "photo") { isPickingPhoto = true }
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

    private func sendPhoto(_ item: PhotosPickerItem) async {
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else { return }
            let type = item.supportedContentTypes.first { $0.conforms(to: .image) } ?? .image
            await session.send(.image(data, contentType: type))
        } catch {
            session.lastError = error.localizedDescription
        }
    }

    private func sendFile(at url: URL) async {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            await session.send(try .file(at: url))
        } catch {
            session.lastError = error.localizedDescription
        }
    }
}
