# ``CommunicateUI``

Observable state and SwiftUI views for apps that use Communicate.

## Overview

``CommunicationSession`` wraps a `Communicator` and publishes what it finds and receives as
observable state on the main actor: the peers on the network, the open connections, the
messages sent and received, and the progress of messages that are still arriving. SwiftUI
views read that state directly.

```swift
@State private var session = CommunicationSession(serviceType: "chat")

var body: some View {
    NavigationSplitView {
        PeerList(session: session)
    } detail: {
        List(session.log) { entry in
            MessageContentView(message: entry.message)
        }
    }
    .task {
        session.startHosting()
        session.startBrowsing()
    }
}
```

## Topics

### Session

- ``CommunicationSession``

### Views

- ``PeerList``
- ``MessageContentView``
