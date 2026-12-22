# Getting started

Add Communicate to an app, let it use the local network, and exchange your first messages.

## Overview

This article walks through the steps an app takes to talk to another device: declaring the
service, publishing or browsing, connecting, and sending and receiving messages.

### Add the package

In Xcode, choose File > Add Package Dependencies and enter the repository URL. In a
`Package.swift` manifest, add:

```swift
.package(url: "https://github.com/hughbe/Communicate", branch: "master")
```

Then add `Communicate` to your target's dependencies, and `CommunicateUI` as well if you want
the SwiftUI views. The package needs iOS 26, macOS 26 or visionOS 26.

### Choose a service type

Devices find each other by a Bonjour service type that you choose. Every device that should
see the others must use the same one. A ``ServiceType`` accepts either a bare name or the full
Bonjour form:

```swift
let communicator = Communicator(serviceType: "chat")      // _chat._tcp
let same = Communicator(serviceType: "_chat._tcp")        // the same type
```

Service type names have at most 15 characters, using letters, digits and hyphens.

### Declare local network use

On iOS and visionOS, the system asks the user before an app can use the local network. Add
these keys to your app's Info.plist, replacing `chat` with your service type:

```xml
<key>NSLocalNetworkUsageDescription</key>
<string>Finds and connects to your other devices on this network.</string>
<key>NSBonjourServices</key>
<array>
    <string>_chat._tcp</string>
</array>
```

A sandboxed Mac app also needs the `com.apple.security.network.server` entitlement to publish,
and `com.apple.security.network.client` to connect.

### Accept connections

Call ``Communicator/publish(advertise:txtRecord:port:onStateChange:handler:)`` to advertise this device
and handle each device that connects. The handler runs once per connection, and the connection
stays open until the handler returns:

```swift
try await communicator.publish { connection in
    for try await message in connection.messages {
        try await connection.send(.text("Got \(message.content.count) bytes"))
    }
}
```

`publish` runs until its task is cancelled, so start it in a task you can cancel, such as a
SwiftUI `.task` modifier.

### Find and connect to devices

``Communicator/peers()`` returns an asynchronous sequence that yields the full list of
devices each time it changes. Pass a ``Peer`` to ``Communicator/connect(to:)``:

```swift
for try await peers in communicator.peers() {
    if let laptop = peers.first(where: { $0.name == "Studio Mac" }) {
        let connection = communicator.connect(to: laptop)
        try await connection.send(.text("Hello"))
        break
    }
}
```

When Bonjour can't see the other device, for example on a network that blocks multicast,
connect to its address directly with ``Communicator/connect(host:port:)``. Pass a fixed
`port` to `publish` so the address stays the same.

### Send messages

``Message`` has helpers for common kinds of content:

```swift
try await connection.send(.text("Hello"))
try await connection.send(.json(score))                  // any Encodable value
try await connection.send(.image(pngData))
try await connection.send(.file(at: documentURL))        // type from the file extension
try await connection.send(.transferable(photo, as: .jpeg))
```

Use ``Message/metadata`` for small key-value pairs your app needs, and
``Message/init(contentType:content:name:metadata:)`` for your own content types:

```swift
let move = Message(
    contentType: UTType(exportedAs: "com.example.chess-move"),
    content: encodedMove,
    metadata: ["game": gameID]
)
```

Several tasks can send on one connection at the same time.

### Receive messages

Read ``Connection/messages`` with `for try await`. The loop ends when the other side says
goodbye with ``Connection/close()``, and throws if the connection fails or the other side breaks the
protocol. To show progress for large messages, call ``Connection/receive(progress:)``
instead:

```swift
while let message = try await connection.receive(progress: { transfer in
    print("\(transfer.name ?? "Message"): \(transfer.fractionCompleted.formatted(.percent))")
}) {
    if message.contentType == .json, let point = try? message.decode(Point.self) {
        print(point)
    } else if let text = message.text {
        print(text)
    }
}
```

### Check whose device you reached

Every connection is encrypted, and nobody on the network can read or change what you send. The
library can't know whether the device at the other end is the one you meant, though. Any device
can advertise any name.

Each device has a ``DeviceIdentity``, and each connection proves the ``PublicIdentity`` of the
device at the other end. Keep your app's identity in the keychain, so other devices can
recognize it the next time it runs:

```swift
let communicator = Communicator(
    serviceType: "chat",
    identity: try DeviceIdentity.stored(in: "com.example.chat")
)
let connection = communicator.connect(to: laptop)
let device = try await connection.opened()
if trustedDevices.contains(device.identity) {
    try await connection.send(.text("Something private"))
}
```

The first time two devices meet, neither has a saved identity to compare. Show a short random
code on one device, ask the user to type it on the other, and check it with a ``CodeExchange``.
On the device where the user typed the code:

```swift
let exchange = try await connection.codeExchange(code: typedCode, role: .typesCode)
try await connection.send(.data(exchange.share))
guard let share = try await connection.receive() else { return }
let proof = try exchange.proof(for: share.content)
try await connection.send(.data(proof.value))
if let reply = try await connection.receive(), proof.matches(reply.content) {
    trustedDevices.insert(try await connection.opened().identity)
}
```

On the device that shows the code:

```swift
guard let share = try await connection.receive() else { return }
attemptsLeft -= 1
let exchange = try await connection.codeExchange(code: shownCode, role: .showsCode)
let proof = try exchange.proof(for: share.content)
try await connection.send(.data(exchange.share))
if let reply = try await connection.receive(), proof.matches(reply.content) {
    try await connection.send(.data(proof.value))
    trustedDevices.insert(try await connection.opened().identity)
}
```

Allow only a few attempts for each code, and limit how many codes can be tried in total.
Otherwise a program on the network could reconnect and guess until it finds one.

### Close the connection

Call ``Connection/close()`` when this side has nothing more to send. The other side's
`messages` loop then ends normally, and it closes too, which ends this side's loop. Then call
``Connection/finish(timeout:)``:

```swift
try await connection.send(.file(at: documentURL))
await connection.close()
for try await reply in connection.messages {
    print(reply)
}
await connection.finish()
```

`finish()` waits until the other side has read everything this side sent. Without it,
releasing the connection can discard data that the system has not yet sent. A handler passed
to `publish` doesn't need to do this, because the communicator finishes each connection when
its handler returns.

Wait for your sends to finish before you call `close()`. Sending on a closed connection throws
``ConnectionError/closed``.

A connection that is dropped without closing ends the other side's loop with
``ProtocolError/endedWithoutGoodbye``. If the other device leaves the network without closing the
connection, receiving fails after about 25 seconds.

### Limit the size of messages

A message is held in memory until all of it has arrived. If your app accepts connections from
devices you don't trust, set the largest message it needs:

```swift
let communicator = Communicator(serviceType: "chat", maximumMessageSize: 10_000_000)
```

A connection to a device that tries to send more fails with ``ProtocolError/messageTooLarge``.

### Use the SwiftUI views

The `CommunicateUI` library has a `CommunicationSession` class that keeps the peers,
connections and message log as observable state, and views such as `PeerList` that show it:

```swift
import CommunicateUI

struct ContentView: View {
    @State private var session = CommunicationSession(serviceType: "chat")

    var body: some View {
        NavigationStack {
            PeerList(session: session)
        }
        .task {
            session.startHosting()
            session.startBrowsing()
        }
    }
}
```

The `CommunicateDemo` target in the package is a complete Mac app built this way.
