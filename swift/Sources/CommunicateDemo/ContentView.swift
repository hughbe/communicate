import Communicate
import CommunicateUI
import SwiftUI

struct ContentView: View {
    @Bindable var session: CommunicationSession
    /// The column an iPhone shows, which has room for only one.
    @State private var column = NavigationSplitViewColumn.sidebar
    @State private var isShowingPairedDevices = false
    @State private var isEnteringAddress = false
    /// Whether the user wants to be visible. iOS can stop the listener while the app is in the
    /// background.
    @State private var isVisible = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationSplitView(preferredCompactColumn: $column) {
            PeerList(session: session)
                .navigationTitle("Nearby")
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    ConnectionPanel(session: session, isVisible: $isVisible) { column = .detail }
                }
                .toolbar {
                    ToolbarItemGroup {
                        Button("Paired Devices", systemImage: "lock.shield") { isShowingPairedDevices = true }
                        Button("Connect by Address", systemImage: "plus") { isEnteringAddress = true }
                    }
                }
                #if os(macOS)
                .navigationSplitViewColumnWidth(min: 260, ideal: 280)
                #endif
        } detail: {
            ConversationView(session: session)
        }
        .pairing(for: session)
        .sheet(isPresented: $isShowingPairedDevices) {
            if let devices = session.trustedDevices { PairedDevicesView(devices: devices) }
        }
        .addressPrompt(isPresented: $isEnteringAddress) { host, port in
            session.connect(host: host, port: port)
        }
        .alert("Something Went Wrong", isPresented: Binding(
            get: { session.lastError != nil },
            set: { if !$0 { session.lastError = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(session.lastError ?? "")
        }
        // A device that is being connected to again still counts, so that its return doesn't move the
        // user to the messages.
        .onChange(of: session.connections.count + session.reconnections.count) { old, new in
            if new > old { column = .detail }
        }
        .onChange(of: isVisible) { updateHosting() }
        .onChange(of: scenePhase, initial: true) {
            guard scenePhase != .background else { return }
            session.startBrowsing()
            updateHosting()
        }
    }

    private func updateHosting() {
        isVisible ? session.startHosting() : session.stopHosting()
    }
}

/// Makes this device visible, and lists the devices it is connected or connecting to.
struct ConnectionPanel: View {
    let session: CommunicationSession
    @Binding var isVisible: Bool
    let showConversation: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(session.connections) { connection in
                HStack {
                    Button(action: showConversation) {
                        Label(connection.peer?.displayName ?? "Unknown Device", systemImage: "checkmark.circle.fill")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows the messages")
                    Button("Disconnect") { session.disconnect(connection) }
                }
            }
            ForEach(session.reconnections) { reconnection in
                HStack {
                    ProgressView()
                        .controlSize(.small)
                    Text("Reconnecting to \(reconnection.device.displayName)…")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Cancel") { session.cancel(reconnection) }
                }
            }
            ForEach(session.pendingConnections) { connection in
                HStack {
                    ProgressView()
                        .controlSize(.small)
                    Text("Connecting…")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Cancel") { session.disconnect(connection) }
                }
            }
            Toggle("Visible to Others", isOn: $isVisible)
            if case .ready(let port?) = session.hostingState {
                Text("Listening on port \(String(port))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        #if !os(macOS)
        .background(.bar)
        #endif
    }
}

/// The devices that can connect without a code.
struct PairedDevicesView: View {
    let devices: TrustedDevices
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(devices.all) { device in
                HStack {
                    VStack(alignment: .leading) {
                        Text(device.name)
                        Text("Paired \(device.pairedAt, format: .dateTime.day().month().hour().minute())")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Forget", role: .destructive) { devices.remove(device) }
                        .buttonStyle(.borderless)
                }
            }
            .overlay {
                if devices.all.isEmpty {
                    ContentUnavailableView(
                        "No Paired Devices",
                        systemImage: "lock.shield",
                        description: Text("A device appears here once you have entered its code.")
                    )
                }
            }
            .navigationTitle("Paired Devices")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(width: 360, height: 300)
        #endif
    }
}

/// Asks for the address of a device that Bonjour can't find, such as the .NET sample on a Mac.
private struct AddressPrompt: ViewModifier {
    @Binding var isPresented: Bool
    let connect: (String, UInt16) -> Void
    @State private var host = ""
    @State private var port = ""

    func body(content: Content) -> some View {
        content.alert("Connect by Address", isPresented: $isPresented) {
            TextField("Host name or IP address", text: $host)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
            TextField("Port", text: $port)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
            Button("Cancel", role: .cancel) {}
            Button("Connect") {
                let host = host.trimmingCharacters(in: .whitespaces)
                if let port = UInt16(port), port > 0, !host.isEmpty { connect(host, port) }
            }
            .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty || (UInt16(port) ?? 0) == 0)
        } message: {
            Text("The other device shows its port when it is visible.")
        }
    }
}

extension View {
    fileprivate func addressPrompt(isPresented: Binding<Bool>, connect: @escaping (String, UInt16) -> Void) -> some View {
        modifier(AddressPrompt(isPresented: isPresented, connect: connect))
    }
}
