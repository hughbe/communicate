# Getting started

Add Communicate to an app, let it use the local network, and exchange your first messages.

## Overview

This article walks through the steps an app takes to talk to another device: declaring the
service, hosting or browsing, connecting, and sending and receiving messages.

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

A sandboxed Mac app also needs the `com.apple.security.network.server` entitlement to host,
and `com.apple.security.network.client` to connect.

### Accept connections

Call ``Communicator/host(advertise:txtRecord:port:onStateChange:onConnectionError:handler:)`` to
advertise this device and handle each device that connects. The handler runs once per connection, and the connection
stays open until the handler returns:

```swift
try await communicator.host { connection in
    for try await message in connection.messages {
        try await connection.send(.text("Got \(message.content.count) bytes"))
    }
}
```

`host` runs until its task is cancelled, so start it in a task you can cancel, such as a
SwiftUI `.task` modifier.

``Connection/device`` has the name of the device that connected and its ``RemoteDevice/identity``. Two
devices can have the same name, so compare identities to tell devices apart.

An error that your handler throws ends that connection only, and the other device sees a dropped
connection. Pass `onConnectionError` to find out about these errors, because nothing else reports them:

```swift
try await communicator.host(onConnectionError: { device, error in
    print("\(device?.name ?? "Unknown device"): \(error.localizedDescription)")
}) { connection in
    try await handle(connection)
}
```

### Find and connect to devices

``Communicator/browse()`` returns an asynchronous sequence that yields the full list of
devices each time it changes. Pass a ``Peer`` to ``Communicator/connect(to:)``:

```swift
for try await peers in communicator.browse() {
    if let laptop = peers.first(where: { $0.name == "Studio Mac" }) {
        let connection = communicator.connect(to: laptop)
        try await connection.send(.text("Hello"))
        break
    }
}
```

When Bonjour can't see the other device, for example on a network that blocks multicast,
connect to its address directly with ``Communicator/connect(host:port:)``. Pass a fixed
`port` to `host` so the address stays the same.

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
instead. It reports each message's progress up to 100%:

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

A text file and a JSON document also have ``Message/text``, so check ``Message/name`` or
``Message/contentType`` first if your app treats them differently.

To save a file, use ``Message/fileName`` and not ``Message/name``. The other device can send any text as
the name, including one that leads to another folder, such as `../../settings.json`:

```swift
let file = folder.appending(path: message.fileName ?? "Untitled")
try message.content.write(to: file, options: .withoutOverwriting)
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

``DeviceIdentity/stored(in:whileLocked:)`` throws a ``KeychainError`` if the app can't use the keychain. If you save
the identity yourself instead, for example in a command-line program, keep
``DeviceIdentity/secretRepresentation`` where only the user can read it, because anyone who has it can
pretend to be this device.

`TrustedDevices()` saves the list in the app's `UserDefaults`, under the key `trustedDevices`. Pass
other `defaults` or another `key` to ``TrustedDevices/init(defaults:key:)`` to change that, or `nil` to
keep the list only in memory. ``TrustedDevices`` and ``PairingHost`` are used on the main actor, because
they are meant to be shown in views.

The device that accepts connections shows the code. Call ``PairingHost/admit(_:)`` first in your
handler, and show the code of each of the host's ``PairingHost/requests``:

```swift
let pairing = PairingHost(trustedDevices: trustedDevices)
try await communicator.host { connection in
    let device = try await pairing.admit(connection)
    for try await message in connection.messages {
        print(device.name, message.text ?? "")
    }
}
```

A SwiftUI view that reads `pairing.requests` updates by itself. In a program without views, watch it in a
task of its own:

```swift
for await requests in Observations({ @MainActor in pairing.requests }) {
    for request in requests { print("Code for \(request.device.name): \(request.code)") }
}
```

The device that connects asks for the code. Call ``Connection/pair(using:code:)`` before you send
anything. It calls your closure only when a code is needed, and again if the code was wrong:

```swift
let connection = communicator.connect(to: laptop)
try await connection.pair(using: trustedDevices) { request in
    try await askUser("Enter the code shown on \(request.device.name)")
}
try await connection.send(.text("Something private"))
```

Throw an error from the closure if the user cancels, for example `CancellationError()`.

Both apps have to pair, or neither. If only one does, both get an error. The app that pairs gets
``PairingError/notPaired``. The other gets ``ProtocolError/unexpectedPairing`` when it receives, and if
it only sends, ``Connection/finish(timeout:)`` returns `false`.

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

If you don't want replies, call only `finish()`, which also closes this side. It discards any messages
that arrive while it waits.

`finish()` waits until the other side has read everything this side sent, and returns whether it did.
Without it, releasing the connection can discard data that the system has not yet sent. A handler passed
to `host` doesn't need to do this, because the communicator finishes each connection when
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

`send` can also throw because of a drop. If your app sends a request and then waits for the reply, put
both in the `do` block, and send the request again on the new connection.

It tries at once, then waits 1, 2, 4, 8 and at most 15 seconds between tries. After 12 tries it
throws the last error. If each new connection drops within ten seconds, perhaps because the other app is
failing, those tries count too, and it throws ``ReconnectionError/keepsDropping``. Pass a
``ReconnectionPolicy`` to change that, and cancel the task to stop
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
device. Compare ``RemoteDevice/identity`` and close the older one.

### Limit the size of messages

A message is held in memory until all of it has arrived, so a device accepts messages of up to 256 MB
unless you choose another limit. Set the largest message that your app needs:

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
    @State private var session = CommunicationSession(
        serviceType: "chat",
        // Without the keychain the app still works, but the user has to type a code each time it runs.
        identity: (try? DeviceIdentity.stored(in: "com.example.chat")) ?? DeviceIdentity(),
        trustedDevices: TrustedDevices()
    )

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

With `identity` and `trustedDevices`, the session pairs every connection, and `pairing(for:)` shows the
codes. Leave out all three if your app doesn't need pairing.

On an iPhone or iPad, also pass a `name`, such as `UIDevice.current.name`.

`send(_:)` sends a message to every connected device, and `send(_:to:)` sends it to one. Each device that
it is sent to gets its own entry in `log`, and an entry's `device` says who sent the message or received
it. If a message can't be sent, `lastError` says why.

While the session waits for a device to answer or for the user to type its code, the connection is in
`pendingConnections`. Call `disconnect(_:)` to cancel it. To reach a device that Bonjour can't find,
call `connect(host:port:)`.

When a connection that this device made drops, the session connects again by itself. Until it
succeeds or gives up, the device is in `reconnections`, and `cancel(_:)` stops it. Set
`reconnectionPolicy` to `nil` to turn this off. `events` records when devices connected,
disconnected and dropped, so that your app can tell the user.

The demo in `swift/Demo` is a complete app built this way, for iPhone, iPad and Mac. To run it, open
`CommunicateDemo.xcodeproj` in Xcode.
