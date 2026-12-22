# Protocol

The bytes that Communicate devices exchange, in version 2 of the protocol.

@Metadata {
    @PageKind(article)
}

## Overview

The Swift package and the .NET library in the repository's `windows` folder both implement
this protocol, and any other implementation that follows it can talk to them.
``WireProtocol`` is the Swift implementation.

Version 2 replaces the formats used by the 2015 Objective-C and C# libraries. Those two
formats were not compatible with each other, and neither is compatible with version 2.

### Connection lifecycle

1. A device that accepts connections listens on a TCP port and advertises it with Bonjour
   (DNS-SD).
2. A device that wants to connect browses for the service, resolves it, and opens a TCP
   connection.
3. Each side sends a `hello` frame that names the protocol version and the device.
4. Either side sends messages at any time. A message is a `header` frame followed by zero
   or more `chunk` frames.
5. A side that has nothing more to send writes a `goodbye` frame. Once both sides have said
   goodbye, each shuts down its half of the TCP connection.

The protocol is symmetric. After the TCP connection opens, there is no difference between the
side that listened and the side that connected.

### Discovery

Devices advertise a Bonjour service of type `_<name>._tcp`, where `<name>` is chosen by the
app, for example `_communicate-demo._tcp`. The service instance name is the device's name as
shown to users. The TXT record is optional and holds app-defined key-value pairs.

Discovery is optional. A device can also connect to a known host name or IP address and port.

On iOS and visionOS, an app must list the service type under `NSBonjourServices` in its
Info.plist and give an `NSLocalNetworkUsageDescription`.

### Frames

Everything sent on the connection is a frame:

```
 byte 0   bytes 1-4        bytes 5 onwards
+--------+----------------+----------------+
|  type  |     length     |     value      |
+--------+----------------+----------------+
```

- **type** is an unsigned byte from the table below.
- **length** is an unsigned 32-bit integer in network byte order (big-endian). It counts
  the bytes of the value only.
- **value** follows immediately. Frames are written back to back with nothing between them.

| Type | Name    | Value                                                  |
|------|---------|--------------------------------------------------------|
| 1    | hello   | JSON object (see Hello below)                      |
| 2    | header  | JSON object (see Header below)                    |
| 3    | chunk   | 4-byte message ID, then content bytes (see Chunk below) |
| 4    | goodbye | Empty                                                  |

A receiver that reads a frame type it does not know must close the connection.

All JSON in the protocol is UTF-8. Senders write object keys in sorted order and do not add
whitespace, which makes the bytes predictable for tests. Receivers must accept any valid JSON
and must ignore keys they do not know, so later revisions of version 2 can add optional keys.

### Hello

The first frame each side sends is a hello. Neither side waits for the other's hello before
sending its own, and a side may send messages straight after its hello.

```json
{"name":"Kitchen iPad","protocolName":"communicate","version":2}
```

| Key            | Type    | Meaning                                         |
|----------------|---------|-------------------------------------------------|
| `protocolName` | string  | Always `"communicate"`.                         |
| `version`      | integer | Always `2` for this version of the protocol.    |
| `name`         | string  | The sender's name, for showing to users.        |

A receiver must close the connection if:

- the first frame it reads is not a hello,
- `protocolName` is not `"communicate"`,
- `version` is not a version it supports, or
- a second hello arrives.

### Messages

A message is content of one type, such as some text, a PNG image or a file, plus a little
metadata. It is sent as a header frame and then as many chunk frames as the content needs.

#### Header

```json
{"contentType":"public.png","id":7,"length":48213,"metadata":{"album":"Holiday"},"name":"beach.png"}
```

| Key           | Type                      | Required | Meaning |
|---------------|---------------------------|----------|---------|
| `id`          | integer, 0 to 4294967295  | Yes      | Identifies the message among this sender's messages on this connection. |
| `contentType` | string                    | Yes      | A [uniform type identifier](https://developer.apple.com/documentation/uniformtypeidentifiers) for the content. |
| `length`      | integer, 0 or more        | Yes      | The total number of content bytes that the message's chunks carry. |
| `name`        | string                    | No       | A name for the content, such as a file name. |
| `metadata`    | object of string values   | No       | App-defined key-value pairs. |

Common content types:

| Content            | `contentType`              |
|--------------------|----------------------------|
| UTF-8 text         | `public.utf8-plain-text`   |
| JSON               | `public.json`              |
| PNG image          | `public.png`               |
| JPEG image         | `public.jpeg`              |
| PDF                | `com.adobe.pdf`            |
| Bytes of no type   | `public.data`              |

Apps can use any identifier, including their own, such as `com.example.score-update`.
Implementations on platforms without uniform type identifiers treat the value as an opaque
string.

Senders number messages from 1 and add 1 for each message, wrapping from 4294967295 to 0. A
sender must not reuse an ID while a message with that ID is still being sent. Each side
numbers its own messages, so both sides can use the same ID at the same time.

#### Chunk

```
 bytes 0-3        bytes 4 onwards
+----------------+----------------+
|   message ID   | content bytes  |
+----------------+----------------+
```

The message ID is an unsigned 32-bit integer in network byte order (big-endian), matching
the `id` in the message's header.

A chunk carries the next part of the content of the message with the given ID. The content
bytes of a message's chunks, in order, make up the whole content. Senders put at most 262144
(256 KiB) content bytes in one chunk. A message whose `length` is 0 has no chunks.

The message is complete when its chunks have delivered `length` bytes. The receiver then
passes it to the app and forgets the ID. Receivers can report progress as chunks arrive.

Chunks of different messages may be interleaved. This lets a sender send a short message
while a large file is still being sent. The chunks of one message always arrive in order,
because TCP keeps the order of bytes.

A receiver must close the connection if:

- a chunk arrives for an ID that has no header,
- a header arrives with an ID that is still in progress,
- a message's chunks carry more than `length` bytes, or
- a frame is larger than the receiver accepts. Both implementations accept hello and header
  values of up to 1 MiB and chunk values of up to 16 MiB plus the 4-byte message ID, or
- a header asks for more content than the receiver is willing to accept. The Swift
  implementation accepts up to 4 GiB by default, and the .NET implementation accepts just
  under 2 GiB, the largest array .NET can allocate.

### Closing

Closing takes two steps, so that neither side releases the connection while data it sent is
still on its way.

1. A side that has finished sending writes a goodbye frame. It keeps reading, because the
   other side may still be sending.
2. Once a side has both written its own goodbye and read the other side's goodbye, it shuts
   down the sending half of its TCP connection.

When a side reads the end of the other side's TCP stream, it knows the other side has read
everything it sent: the other side only shuts down after reading this side's goodbye, which
follows all of this side's messages. The side can then close the connection.

A side that stops waiting, for example after a timeout, closes the connection anyway. Data it
sent may then be lost.

If the TCP stream ends before a goodbye arrives, the receiver treats it as an error. The
connection was lost, or the other side stopped without closing it properly.

### Worked example

Device "A" connects, sends the text `Hi`, and says goodbye. These are the exact bytes it
writes, as checked by the `pinnedBytes` test in `swift/Tests/CommunicateTests/WireProtocolTests.swift`
and the `A_connection_writes_exactly_the_documented_bytes` test in the .NET library:

```
01 00 00 00 35                      hello, 53 bytes
{"name":"A","protocolName":"communicate","version":2}

02 00 00 00 3a                      header, 58 bytes
{"contentType":"public.utf8-plain-text","id":1,"length":2}

03 00 00 00 06                      chunk, 6 bytes
00 00 00 01                         message 1
48 69                               "Hi"

04 00 00 00 00                      goodbye, 0 bytes
```

The whole exchange is 137 bytes. Device "A" shuts down its sending half after it has read the
other device's goodbye.

### Changes from version 1

Version 1 was never a single format. The Objective-C library used a 14-byte prefix with a
2-byte type, and the C# library used a 16-byte prefix with a 4-byte type. Both used
little-endian lengths and had no hello. Version 2 differs from both:

- Every connection starts with a hello that names the protocol and version.
- Content is labelled with a uniform type identifier instead of a numeric type.
- Content travels in chunks tagged with a message ID, so messages can be interleaved and
  receivers can report progress.
- Lengths are big-endian.
- A goodbye frame replaces the old termination message.
