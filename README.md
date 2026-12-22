# Communicate

Communicate finds nearby devices on the local network and sends them text, images, files and
data. It works between iPhone, iPad, Mac, Apple Vision Pro and Windows, because the Swift
package and the .NET library speak the same protocol.

```swift
import Communicate

let communicator = Communicator(serviceType: "chat")

// Accept connections and print what arrives.
try await communicator.publish { connection in
    for try await message in connection.messages {
        print("\(connection): \(message.text ?? message.description)")
    }
}
```

```swift
// Find a device and send it a message.
for try await peers in communicator.peers() {
    guard let peer = peers.first else { continue }
    let connection = communicator.connect(to: peer)
    try await connection.send(.text("Hello"))
    try await connection.send(.file(at: photoURL))
    await connection.finish()  // Says goodbye and waits until the device has everything.
    break
}
```

## Features

- Discovery with Bonjour, as an `AsyncSequence` of nearby devices.
- Messages carry a uniform type identifier, so the receiver knows whether it has text, JSON,
  an image, a file, or a type your app defines.
- Every connection is encrypted. The keys combine P-256 with the post-quantum method ML-KEM-768,
  so a recording made today can't be read later by breaking only one of them.
- Pairing with a six-digit code that the user types once. After that either device can connect to the
  other without one. `CommunicateUI` has the screens.
- Automatic reconnecting when a connection drops, to the same device and without a new code.
- Large messages are sent in 256 KiB chunks. The receiver can report progress, and messages
  sent from several tasks at once are interleaved so a short one doesn't wait behind a file.
- Built on the async Network framework APIs, with Swift 6 strict concurrency.
- `CommunicateUI` adds an `@Observable` session and SwiftUI views.
- A .NET library for Windows that talks to the Swift package.

## Requirements

| Library             | Platforms                          |
|---------------------|------------------------------------|
| Swift package       | iOS 26, macOS 26, visionOS 26      |
| .NET library        | .NET 11 or later on Windows 10 or later |

## Installation

### Swift

Add the package in Xcode with File > Add Package Dependencies, or in `Package.swift`:

```swift
.package(url: "https://github.com/hughbe/Communicate", branch: "master")
```

Then add `Communicate`, and `CommunicateUI` if you want the SwiftUI views, to your target.

On iOS and visionOS, add your service type and a usage description to the app's Info.plist,
or the system blocks discovery:

```xml
<key>NSLocalNetworkUsageDescription</key>
<string>Finds and connects to your other devices on this network.</string>
<key>NSBonjourServices</key>
<array>
    <string>_chat._tcp</string>
</array>
```

### .NET

See [dotnet/README.md](dotnet/README.md).

## Documentation

The Swift package has DocC documentation. In Xcode, choose Product > Build Documentation. The
articles are also readable on GitHub:

- [Getting started](swift/Sources/Communicate/Communicate.docc/GettingStarted.md) covers setup,
  publishing, browsing, sending, receiving, pairing, reconnecting and the SwiftUI views.
- [Protocol](swift/Sources/Communicate/Communicate.docc/Protocol.md) is the specification of the
  bytes on the wire, with diagrams and a worked example. Read it if you want to write a
  Communicate implementation for another platform.

## Demo

`CommunicateDemo` is an app for iPhone, iPad and Mac that finds other devices, connects to them, and
sends text, photos, videos, sound recordings and files.

On a Mac, run it with:

```bash
swift run CommunicateDemo
```

The camera and microphone don't work that way, because macOS only lets an app use them if it says why.
To use them, open `swift/Demo/CommunicateDemo.xcodeproj` in Xcode and run it with **My Mac** as the
destination.

You can run the demo twice on one Mac. It asks for a pairing code each time it runs, because the Mac version
doesn't save the devices it paired with.

On an iPhone or iPad:

1. Open `swift/Demo/CommunicateDemo.xcodeproj` in Xcode and choose your team under **Signing &
   Capabilities**.
2. Run it on the device, and allow it to find devices on your local network when it asks.
3. Turn on **Visible to Others** on one device. Choose that device in the list on the other one, then
   type the code that the first device shows.

The conversation shows when devices connect and disconnect. If the connection drops, the device that
made it tries to connect again for a few minutes. That doesn't work if you quit the Mac version and
start it again, because it then has a new identity.

To connect to a device that isn't in the list, click **+** and enter its address and port. The .NET
sample needs this on a Mac or Linux, where it can't advertise itself. The
[.NET guide](dotnet/README.md#sample) explains how to run it.

## Tests

```bash
swift test
```

The tests check the exact bytes a connection writes against the protocol specification, and
send messages over real TCP connections on this machine. The encryption is checked against
published results for the Noise framework and against a separate implementation in Python. Nobody
outside the project has reviewed it.

`dotnet test`, run in `dotnet`, does the same for the .NET library. `scripts/test-interop.sh`
checks that the two libraries can talk to each other.

GitHub runs all of these for every pull request and every change to `master`, with the .NET tests
on both Windows and Linux.

## Folders

| Folder | Contents |
| ------ | -------- |
| `swift` | The Swift package's sources and tests, and the Xcode project of the iPhone demo. `Package.swift` is at the root, where Swift Package Manager looks for it |
| `dotnet` | The .NET library, its tests and a command-line sample |
| `scripts` | The test that runs both libraries against each other, and the script that calculates `testdata` |
| `testdata` | Values that the encryption tests of both libraries are checked against |

## The 2015 libraries

This is a rewrite of the 2015 Objective-C and C# libraries. The API and the protocol have both
changed, so devices that use it can't talk to devices running the old libraries.

## License

MIT
