# ``Communicate``

Find nearby devices and send them text, images, files and data, between iPhone, iPad, Mac,
Apple Vision Pro and Windows.

## Overview

Communicate finds other devices on the local network with Bonjour, connects to them over TCP,
and sends ``Message`` values in both directions. A message is some bytes with a
uniform type identifier that says what they are, such as UTF-8 text, a PNG image or a JSON
document. Large messages are split into chunks, so the receiver can show progress and a
short message is not held up by a file that is still being sent.

The library uses Swift concurrency throughout. Discovery is an `AsyncSequence` of peer lists,
incoming connections are handled in an `async` closure, and a connection's messages are an
`AsyncSequence` you read with `for try await`.

```swift
let communicator = Communicator(serviceType: "chat")

// On one device:
try await communicator.publish { connection in
    for try await message in connection.messages {
        print("\(connection) sent \(message.text ?? message.description)")
    }
}

// On another device:
for try await peers in communicator.peers() {
    guard let peer = peers.first else { continue }
    let connection = communicator.connect(to: peer)
    try await connection.send(.text("Hello"))
    await connection.finish()
    break
}
```

Every connection is encrypted, with keys that combine an elliptic curve and the post-quantum
method ML-KEM. Before you send anything private, pair the devices with a code that the user types,
as <doc:GettingStarted> describes.

The `CommunicateUI` library builds on this with an observable session object and SwiftUI views.

Devices running the .NET library from the repository's `dotnet` folder use the same
<doc:Protocol>, so an iPhone can talk to a Windows PC as easily as to a Mac.

## Topics

### Essentials

- <doc:GettingStarted>
- ``Communicator``
- ``Connection``
- ``Message``

### Discovery

- ``Peer``
- ``ServiceType``
- ``Communicator/peers()``
- ``Communicator/publish(advertise:txtRecord:port:onStateChange:handler:)``
- ``Communicator/ListenerState``

### Pairing

- ``PairingHost``
- ``Connection/pair(using:code:)``
- ``CodeRequest``
- ``TrustedDevices``
- ``TrustedDevice``
- ``PairingError``
- ``Pairing``

### Connecting again

- ``Connection/reconnect(using:policy:onAttempt:)``
- ``Connection/isDrop(_:)``
- ``ReconnectionPolicy``
- ``ReconnectionError``

### Identities and codes

- ``DeviceIdentity``
- ``PublicIdentity``
- ``Connection/RemoteDevice``
- ``CodeExchange``
- ``CodeExchangeError``
- ``KeychainError``

### Protocol

- <doc:Protocol>
- ``WireProtocol``
- ``MessageAssembler``
- ``ProtocolError``
- ``ConnectionError``
