import Communicate
import CommunicateUI
import SwiftUI
import UniformTypeIdentifiers

/// A small Mac app that hosts or joins other Communicate devices and exchanges text, images
/// and files with them. Run it with `swift run CommunicateDemo` on two Macs on the same
/// network, or twice on one Mac. It forgets the devices it paired with when it quits.
@main
struct CommunicateDemoApp: App {
    @State private var session = CommunicationSession(
        serviceType: "communicate-demo",
        trustedDevices: TrustedDevices(defaults: nil)
    )

    init() {
        // `swift run` starts a bare executable, which macOS doesn't give a Dock icon or
        // keyboard focus unless it asks.
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate()
    }

    var body: some Scene {
        WindowGroup("Communicate") {
            ContentView(session: session)
                .frame(minWidth: 640, minHeight: 420)
        }
    }
}

struct ContentView: View {
    @Bindable var session: CommunicationSession
    @State private var draft = ""
    @State private var isImporting = false

    var body: some View {
        NavigationSplitView {
            PeerList(session: session)
                .navigationTitle("Nearby")
                .safeAreaInset(edge: .bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Visible to others", isOn: Binding(
                            get: { session.isHosting },
                            set: { $0 ? session.startHosting() : session.stopHosting() }
                        ))
                        if case .ready(let port?) = session.hostingState {
                            Text("Listening on port \(String(port))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding()
                }
        } detail: {
            VStack(spacing: 0) {
                conversation
                Divider()
                composer
            }
            .navigationTitle(session.connections.isEmpty
                             ? "Not Connected"
                             : "\(session.connections.count) Connected")
        }
        .task { session.startBrowsing() }
        .pairing(for: session)
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.item]) { result in
            guard case .success(let url) = result else { return }
            Task { await sendFile(at: url) }
        }
        .alert("Something Went Wrong", isPresented: Binding(
            get: { session.lastError != nil },
            set: { if !$0 { session.lastError = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(session.lastError ?? "")
        }
    }

    private var conversation: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(session.log) { entry in
                    HStack {
                        if entry.direction == .sent { Spacer(minLength: 80) }
                        MessageContentView(message: entry.message)
                            .padding(10)
                            .background(
                                entry.direction == .sent ? AnyShapeStyle(.tint.opacity(0.2)) : AnyShapeStyle(.quaternary),
                                in: .rect(cornerRadius: 12)
                            )
                        if entry.direction == .received { Spacer(minLength: 80) }
                    }
                }
            }
            .padding()
        }
        .defaultScrollAnchor(.bottom)
        .overlay {
            if session.log.isEmpty {
                ContentUnavailableView(
                    "No Messages",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("Connect to a device, then send text, or drop an image or file here.")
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
            Button("Attach File", systemImage: "paperclip") { isImporting = true }
                .labelStyle(.iconOnly)
            TextField("Message", text: $draft)
                .textFieldStyle(.roundedBorder)
                .onSubmit(sendDraft)
            Button("Send", action: sendDraft)
                .keyboardShortcut(.defaultAction)
        }
        .disabled(session.connections.isEmpty)
        .padding()
    }

    private func sendDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        Task { await session.send(.text(text)) }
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
