# Communicate for .NET

This library lets a Windows PC find and talk to devices running Communicate: iPhones, iPads,
Macs and Apple Vision Pro using the Swift package, and other PCs using this library. It speaks
version 1 of the [Communicate protocol](../swift/Sources/Communicate/Communicate.docc/Protocol.md).

```csharp
using Communicate;

var communicator = new Communicator("chat");

// Accept connections and print what arrives.
await communicator.HostAsync(async (connection, cancellationToken) =>
{
    await foreach (var message in connection.ReceiveAllAsync(cancellationToken))
    {
        Console.WriteLine($"{connection}: {message.Text ?? message.ToString()}");
    }
});
```

```csharp
// Find a device and send it a file.
await foreach (var peers in communicator.BrowseAsync())
{
    if (peers.Count == 0)
    {
        continue;
    }
    await using var connection = await communicator.ConnectAsync(peers[0]);
    await connection.SendAsync(await Message.FromFileAsync(@"C:\Photos\beach.jpg"));
    await connection.FinishAsync(); // Says goodbye and waits until the device has everything.
    break;
}
```

## Requirements

- .NET 11 or later.
- [BouncyCastle.Cryptography](https://www.nuget.org/packages/BouncyCastle.Cryptography), which
  NuGet installs with the library. It provides ML-KEM, part of the encryption, on systems where
  .NET doesn't have it.
- Windows 10 or later for Bonjour discovery and advertising. The library uses the DNS-SD
  functions built into Windows, so there is nothing else to install.

Connecting by address and accepting connections without Bonjour work on any operating system
.NET supports. The tests connect this way.

## Using the library

### Service types

Devices find each other by a Bonjour service type. Use the same one as your app's Swift
version, which lists it under `NSBonjourServices` in its Info.plist. `"chat"` and
`"_chat._tcp"` are the same type.

### Accepting connections

`HostAsync` listens on a TCP port, advertises it with Bonjour, and calls your handler for
each connection. It runs until its cancellation token is cancelled, and then throws
`OperationCanceledException`. When a handler returns, the communicator says goodbye on that connection
and waits for the other side to finish. `connection.Device` has the other device's name and identity.

Pass `HostOptions` to choose a port, advertise a TXT record, or find out about errors:

```csharp
await communicator.HostAsync(handler, new HostOptions
{
    Port = 52000,
    TxtRecord = new Dictionary<string, string> { ["room"] = "Kitchen" },
    Listening = port => Console.WriteLine($"Listening on port {port}"),
    ConnectionFailed = (device, exception) => Console.WriteLine($"{device?.Name}: {exception.Message}"),
}, cancellationToken);
```

An exception that your handler throws ends that connection only. Nothing reports it apart from
`ConnectionFailed`, and to the other device it looks as if the connection dropped.

Advertising with Bonjour works only on Windows. On other systems, set `Advertise` to `false` in the
options and connect to this computer by its address.

Windows Firewall asks the user whether to allow the app to accept connections the first time
it listens.

### Finding devices

`BrowseAsync` yields the full list of devices, sorted by name, every time it changes. Each
`Peer` has a name, host name, port, IP addresses and TXT record. Pass it to `ConnectAsync`.
When Bonjour can't see a device, connect to its address with
`communicator.ConnectAsync(host, port)`.

Windows limits the names that this computer can advertise. A dot becomes a hyphen, so "PC No. 1"
is advertised as "PC No- 1". If a name has letters outside ASCII, Windows advertises all of it in
lower case. Once devices connect, `connection.Device.Name` has the exact name. Names of other devices
aren't changed.

### Sending and receiving

```csharp
await connection.SendAsync(Message.FromText("Hello"));
await connection.SendAsync(Message.FromJson(new Score("Ana", 12)));
await connection.SendAsync(Message.FromImage(pngBytes));
await connection.SendAsync(await Message.FromFileAsync(path));
await connection.SendAsync(new Message("com.example.chess-move", moveBytes,
    metadata: new Dictionary<string, string> { ["game"] = gameId }));
```

A message's `ContentType` is an Apple uniform type identifier. `ContentTypes` has constants
for common ones and maps file extensions to them. Several threads can send on one connection
at once.

`ReceiveAllAsync` yields messages until the other side says goodbye. To report progress for
large messages, call `ReceiveAsync` with an `IProgress<Transfer>`, which goes up to 100%.
`ReceiveAsync` returns `null` after the other side's goodbye, and throws `ProtocolException` if the other side breaks
the protocol or disconnects without saying goodbye.

`Text` is also set for text files and JSON, so check `Name` or `ContentType` first if your app treats
them differently. To save a file, use `FileName` and not `Name`. The other device can send any text as
the name, including one that leads to another folder, such as `..\settings.json`:

```csharp
var path = Path.Combine(folder, message.FileName ?? "Untitled");
await using var file = new FileStream(path, FileMode.CreateNew);
await file.WriteAsync(message.Content);
```

### Pairing

Every connection is encrypted, and nobody on the network can read or change what you send. Any
device can claim any name, though, and any device can connect to yours. Pairing lets the user decide
which devices to trust. The first time two devices connect, one shows a six-digit code and the user
types it on the other. After that either one can connect to the other without a code.

Give the communicator an identity that is saved in a file, so that other devices can recognize this one
the next time your app runs, and make one list of trusted devices:

```csharp
var communicator = new Communicator("chat", identity: DeviceIdentity.LoadOrCreate(Path.Combine(appDataFolder, "identity")));
var trustedDevices = new TrustedDevices(Path.Combine(appDataFolder, "devices.json"));
```

Anyone who can read the identity file can pretend to be this device, so keep it in a folder that belongs
to the user, such as the one that `Environment.SpecialFolder.LocalApplicationData` stands for. To encrypt
it as well, save `SecretRepresentation` yourself, for example with `ProtectedData` on Windows, and read it
with `DeviceIdentity.FromSecretRepresentation`.

The device that accepts connections shows the code. Call `AdmitAsync` first in your handler, and
show the code of each of the host's `Requests`:

```csharp
var pairing = new PairingHost(trustedDevices);
pairing.RequestsChanged += (_, _) => ShowCodes(pairing.Requests);
await communicator.HostAsync(async (connection, cancellationToken) =>
{
    var device = await pairing.AdmitAsync(connection, cancellationToken);
    await foreach (var message in connection.ReceiveAllAsync(cancellationToken))
    {
        Console.WriteLine($"{device.Name}: {message.Text}");
    }
});
```

The device that connects asks for the code. Call `PairAsync` before you send anything. It calls your
function only when a code is needed, and again if the code was wrong:

```csharp
var connection = await communicator.ConnectAsync(peer);
await connection.PairAsync(trustedDevices, (request, cancellationToken) =>
    AskUserAsync($"Enter the code shown on {request.Device.Name}", cancellationToken));
await connection.SendAsync(Message.FromText("Something private"));
```

Throw from the function if the user cancels, for example an `OperationCanceledException`.
`PairingException` says why two devices didn't pair.

Both apps have to pair, or neither. If only one does, both get an error. The app that pairs gets
`PairingError.NotPaired`. The other gets `ProtocolError.UnexpectedPairing` when it receives, and if it
only sends, `FinishAsync` returns `false`.

`RequestsChanged` and `TrustedDevices.Changed` are raised on whichever thread made the change, so
switch to your app's main thread before you update its windows.

### Closing

Call `CloseAsync` when this side has nothing more to send. Keep receiving until the other side
says goodbye too, then call `FinishAsync` and dispose the connection. `FinishAsync` waits until the
other side has read everything this side sent, and returns whether it did. If you don't want replies,
call only `FinishAsync`, which also closes this side.

Wait for your sends to finish before you call `CloseAsync`. Sending on a closed connection
throws `InvalidOperationException`. Cancelling a send partway through also closes the
connection, because the other side couldn't make sense of what followed.

### Connecting again after a drop

A connection drops when a device leaves the network, goes to sleep or quits the app. The device that
made the connection can make it again:

```csharp
while (true)
{
    try
    {
        await foreach (var message in connection.ReceiveAllAsync())
        {
            Console.WriteLine(message.Text);
        }
        break; // The other device said goodbye.
    }
    catch (Exception exception) when (Connection.IsDrop(exception))
    {
        var dropped = connection;
        connection = await dropped.ReconnectAsync(trustedDevices);
        await dropped.DisposeAsync();
    }
}
await connection.FinishAsync();
await connection.DisposeAsync();
```

`SendAsync` can also throw because of a drop. If your app sends a request and then waits for the reply,
put both in the `try` block, and send the request again on the new connection. Keep code that can fail
for other reasons, such as saving a file, out of it.

It tries at once, then waits 1, 2, 4, 8 and at most 15 seconds between tries, and gives up after 12.
If each new connection drops within ten seconds, perhaps because the other app is failing, those tries
count too, and it throws `ReconnectionError.KeepsDropping`.
Pass a `ReconnectionPolicy` to change that. It never asks the user for a code. If a different device
answers, or one of the two no longer trusts the other, it throws a `ReconnectionException`.

Messages aren't sent again, and one that you sent just before the drop may not have arrived.

### Limiting the size of messages

A message is held in memory until all of it has arrived, so a device accepts messages of up to 256 MB
unless you choose another limit. Set the largest message that your app needs:

```csharp
var communicator = new Communicator("chat") { MaximumMessageSize = 10_000_000 };
```

A connection to a device that tries to send more fails with `ProtocolError.MessageTooLarge`.

### Native AOT

The library is trimming- and AOT-compatible. `Message.FromJson` and `Message.ReadJson` have
overloads that take a `JsonTypeInfo<T>` from a `JsonSerializerContext` for AOT apps.

## Sample

`samples/CommunicateChat` is a command-line chat that talks to other copies of itself and to
the repository's Communicate Demo app for iPhone, iPad and Mac. Both use the `communicate-demo`
service type.

```bash
dotnet run --project samples/CommunicateChat -- listen
```

```bash
dotnet run --project samples/CommunicateChat -- connect 192.168.1.20 52000
```

The program that accepts the connection prints a pairing code, and the other asks for it. The sample
doesn't save the devices it paired with, so it asks each time it runs. Add `--no-pairing` to talk to
an app that doesn't pair. Run it with no arguments to see every command.

## Tests

```bash
dotnet test
```

The tests check the exact bytes a connection writes against the protocol specification, and
send messages over real TCP connections on this machine. `scripts/test-interop.sh`, at the
root of the repository, runs the Swift package against the sample to check that the two
implementations work together. It needs a Mac with both Xcode and the .NET SDK.

GitHub runs the tests on Windows and Linux with .NET's own ML-KEM, and they also check
BouncyCastle's. On Windows, they also advertise devices with Bonjour and find them again on the same
computer, and find imitations of Apple devices.

## What has not been tested

Nobody has yet used Bonjour to find a real iPhone, iPad or Mac from a Windows PC, or a Windows PC
from one of them.
