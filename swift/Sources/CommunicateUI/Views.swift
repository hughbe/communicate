import Communicate
import SwiftUI

/// A list of the peers a ``CommunicationSession`` has found, with a button to connect to each.
public struct PeerList: View {
    private let session: CommunicationSession
    private let onConnect: ((Connection) -> Void)?

    /// Creates a list of the peers that `session` has found.
    ///
    /// - Parameters:
    ///   - session: The session whose ``CommunicationSession/peers`` the list shows.
    ///   - onConnect: Called after the user picks a peer and the session connects to it.
    public init(session: CommunicationSession, onConnect: ((Connection) -> Void)? = nil) {
        self.session = session
        self.onConnect = onConnect
    }

    public var body: some View {
        List(session.peers) { peer in
            Button {
                let connection = session.connect(to: peer)
                onConnect?(connection)
            } label: {
                LabeledContent {
                    Image(systemName: "chevron.forward")
                        .foregroundStyle(.tertiary)
                } label: {
                    Label(peer.name, systemImage: "network")
                }
                // Without this, only the name and the icons respond to a tap.
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
        .overlay {
            if session.peers.isEmpty {
                ContentUnavailableView {
                    Label("No Devices Found", systemImage: "antenna.radiowaves.left.and.right")
                } description: {
                    Text(session.isBrowsing
                         ? "Devices running \(session.communicator.serviceType.name) on this network appear here."
                         : "Start browsing to look for devices.")
                }
            }
        }
    }
}

/// Shows the contents of a message: text, an image, a file name or a byte count.
public struct MessageContentView: View {
    private let message: Message

    /// Creates a view that shows `message`.
    public init(message: Message) {
        self.message = message
    }

    public var body: some View {
        if let text = message.text {
            Text(text)
                .font(message.contentType.conforms(to: .json) ? .body.monospaced() : .body)
                .textSelection(.enabled)
        } else if message.isImage {
            imageView
        } else {
            Label {
                Text(message.name ?? message.contentType.localizedDescription ?? "Data")
                Text(Int64(message.content.count), format: .byteCount(style: .file))
                    .foregroundStyle(.secondary)
            } icon: {
                Image(systemName: "doc")
            }
        }
    }

    @ViewBuilder
    private var imageView: some View {
        if let image = Image(data: message.content) {
            image
                .resizable()
                .scaledToFit()
                .frame(maxHeight: 200)
                .clipShape(.rect(cornerRadius: 8))
        } else {
            Label(message.name ?? "Image", systemImage: "photo")
        }
    }
}

extension Image {
    /// Creates an image from encoded image data such as PNG or JPEG.
    init?(data: Data) {
        #if canImport(UIKit)
        guard let image = UIImage(data: data) else { return nil }
        self.init(uiImage: image)
        #elseif canImport(AppKit)
        guard let image = NSImage(data: data) else { return nil }
        self.init(nsImage: image)
        #endif
    }
}
