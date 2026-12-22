# ``CommunicateUI``

Observable state and SwiftUI views for apps that use Communicate.

## Overview

``CommunicationSession`` wraps a `Communicator` and publishes what it finds and receives as
observable state on the main actor: the peers on the network, the open connections, the
messages sent and received, and the progress of messages that are still arriving. SwiftUI
views read that state directly.

```swift
@State private var session = CommunicationSession(
    serviceType: "chat",
    identity: (try? DeviceIdentity.stored(in: "com.example.chat")) ?? DeviceIdentity(),
    trustedDevices: TrustedDevices()
)

var body: some View {
    NavigationSplitView {
        PeerList(session: session)
    } detail: {
        List(session.log) { entry in
            MessageContentView(message: entry.message)
        }
    }
    .pairing(for: session)
    .task {
        session.startHosting()
        session.startBrowsing()
    }
}
```

When you give the session an identity and a list of trusted devices, it pairs every connection before the
connection counts as open. ``SwiftUICore/View/pairing(for:)`` shows the code on the device that is
connected to, and asks for it on the other. An app that doesn't use a session can pair with
``PairingPrompt`` and ``SwiftUICore/View/pairingRequests(_:)``.

If a connection that this device made drops, the session makes it again without asking the user
anything. Show ``CommunicationSession/reconnections`` while that happens, and
``CommunicationSession/events`` to tell the user when devices connect and disconnect.

``MessageContentView`` shows text and images, and plays sound and video. To send a photo or video
that the user chose in a `PhotosPicker`, load it with `Message.picked(_:)`. It keeps the original
format, and it works on a Mac, where the picker doesn't provide photos as plain `Data`.

## Topics

### Session

- ``CommunicationSession``

### Views

- ``PeerList``
- ``MessageContentView``

### Pairing

- ``SwiftUICore/View/pairing(for:)``
- ``PairingPrompt``
- ``SwiftUICore/View/pairingPrompt(_:)``
- ``SwiftUICore/View/pairingRequests(_:)``
- ``PairingCodeEntry``
- ``PairingCodeView``
