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

### Pair devices

Every connection is encrypted, and nobody on the network can read or change what you send. The
library can't know whether the device at the other end is the one you meant, though. Any device
can advertise any name, and any device can connect to yours.

Pairing solves this. The first time two devices connect, one shows a six-digit code and the user
types it on the other. The devices then trust each other, and either one can connect to the other
without a code.

Keep your app's ``DeviceIdentity`` in the keychain, so that other devices can recognize it the next
time it runs, and make one list of ``TrustedDevices``:

```swift
let communicator = Communicator(
    serviceType: "chat",
    identity: try DeviceIdentity.stored(in: "com.example.chat")
)
let trustedDevices = TrustedDevices()
```

The device that accepts connections shows the code. Call ``PairingHost/admit(_:)`` first in your
handler, and show the code of each of the host's ``PairingHost/requests``:

```swift
let pairing = PairingHost(trustedDevices: trustedDevices)
try await communicator.publish { connection in
    let device = try await pairing.admit(connection)
    for try await message in connection.messages {
        print(device.name, message.text ?? "")
    }
}
```

The device that connects asks for the code. Call ``Connection/pair(using:code:)`` before you send
anything. It calls your closure only when a code is needed, and again if the code was wrong:

```swift
let connection = communicator.connect(to: laptop)
try await connection.pair(using: trustedDevices) { request in
    try await askUser("Enter the code shown on \(request.device.displayName)")
}
try await connection.send(.text("Something private"))
```

Both apps have to pair. If only one does, its connections fail with an error.

The host limits how many codes can be guessed. A device gets three tries for each code, and after
ten wrong codes in ten minutes no new device can pair for a while. Devices that you trust can still
connect.

Show the user ``TrustedDevices/all`` and let them remove devices. Removing one doesn't close a
connection that is already open.

With SwiftUI you don't have to build the screens. `CommunicateUI` has a `PairingPrompt` that you can
use in place of the closure, and the view modifiers `pairingPrompt(_:)` and `pairingRequests(_:)`.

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

### Connect again after a drop

A connection drops when a device leaves the network, goes to sleep or quits the app. iOS also drops an
app's connections when it suspends the app, for example a while after the user locks the phone. The
device that made the connection can make it again with
``Connection/reconnect(using:policy:onAttempt:)``:

```swift
var connection = communicator.connect(to: peer)
try await connection.pair(using: trustedDevices, code: askUser)
while true {
    do {
        for try await message in connection.messages { show(message) }
        break  // The other device said goodbye.
    } catch where Connection.isDrop(error) {
        connection = try await connection.reconnect(using: trustedDevices)
    }
}
```

It tries at once, then waits 1, 2, 4, 8 and at most 15 seconds between tries. After 12 tries it
throws the last error. Pass a ``ReconnectionPolicy`` to change that, and cancel the task to stop
sooner.

The new connection is always to the same device, and the user is never asked for a code. If another
device answers, or one of the two devices no longer trusts the other, it throws a
``ReconnectionError``. Pass `nil` as `trustedDevices` if your app doesn't pair. Give the communicator
of the device that is connected to a ``DeviceIdentity`` that you save, because a device with a new
identity counts as a different one.

Messages aren't sent again. One that you sent just before the drop may not have arrived, even though
`send` returned. If that matters to your app, have the other device confirm what it received.

A device that accepts connections has nothing to do, apart from expecting the same device to connect
again. That can happen before it notices the drop, so it may briefly have two connections to one
device. Compare ``Connection/RemoteDevice/identity`` and close the older one.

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
import Communicate
import CommunicateUI

struct ContentView: View {
    @State private var session = CommunicationSession(serviceType: "chat", trustedDevices: TrustedDevices())

    var body: some View {
        NavigationStack {
            PeerList(session: session)
        }
        .pairing(for: session)
        .task {
            session.startHosting()
            session.startBrowsing()
        }
    }
}
```

With `trustedDevices`, the session pairs every connection, and `pairing(for:)` shows the codes. Leave
both out if your app doesn't need pairing.

While the session waits for a device to answer or for the user to type its code, the connection is in
`pendingConnections`. Call `disconnect(_:)` to cancel it. To reach a device that Bonjour can't find,
call `connect(host:port:)`.

When a connection that this device made drops, the session connects again by itself. Until it
succeeds or gives up, the device is in `reconnections`, and `cancel(_:)` stops it. Set
`reconnectionPolicy` to `nil` to turn this off. `events` records when devices connected,
disconnected and dropped, so that your app can tell the user.

The `CommunicateDemo` target in the package is a complete app built this way. It runs on a Mac with
`swift run CommunicateDemo`, and on an iPhone or iPad from `swift/Demo/CommunicateDemo.xcodeproj`.
