# Protocol

The bytes that Communicate devices exchange, in version 1 of the protocol.

@Metadata {
    @PageKind(article)
}

## Overview

The Swift package and the .NET library in the repository's `dotnet` folder both implement
this protocol, and any other implementation that follows it can talk to them.
The Swift
implementation is in `WireProtocol.swift`.

The protocol isn't compatible with the 2015 Objective-C and C# libraries, which used formats without
a version number.

### Connection lifecycle

1. A device that accepts connections listens on a TCP port and advertises it with Bonjour
   (DNS-SD).
2. A device that wants to connect browses for the service, resolves it, and opens a TCP
   connection.
3. Each side sends a `hello` frame that names the protocol version.
4. The two sides exchange three `handshake` frames. These agree on new encryption keys, prove
   each side's identity, and tell each side the other's name.
5. If the app uses pairing, the two sides exchange `pairing` frames until each knows that it
   trusts the other.
6. Either side sends messages at any time, encrypted. A message is a `header` frame followed by
   zero or more `chunk` frames.
7. A side that has nothing more to send writes a `goodbye` frame. Once both sides have said
   goodbye, each shuts down its half of the TCP connection.

In the handshake, the side that opened the TCP connection is the *initiator* and the side that
accepted it is the *responder*. Pairing depends on which side is which too. After that there is no
difference between them.

### Discovery

Devices advertise a Bonjour service of type `_<name>._tcp`, where `<name>` is chosen by the
app, for example `_communicate-demo._tcp`. The service instance name is the device's name as
shown to users. The TXT record is optional and holds app-defined key-value pairs.

Discovery is optional. A device can also connect to a known host name or IP address and port.

On iOS and visionOS, an app must list the service type under `NSBonjourServices` in its
Info.plist and give an `NSLocalNetworkUsageDescription`.

### Frames

Hellos, handshake messages and everything that is encrypted are frames:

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

| Type | Name      | Value                                                   |
|------|-----------|---------------------------------------------------------|
| 1    | hello     | JSON object (see Hello below)                           |
| 2    | header    | JSON object (see Header below)                          |
| 3    | chunk     | 4-byte message ID, then content bytes (see Chunk below) |
| 4    | goodbye   | Empty                                                   |
| 5    | handshake | One handshake message (see Handshake below)             |
| 6    | pairing   | JSON object (see Pairing below)                         |

Hello and handshake frames are sent as they are, and only before the encryption starts. The
other frames are sent only inside encrypted records.

A receiver that reads a frame type it does not know must close the connection.

All JSON in the protocol is UTF-8. Senders write object keys in sorted order and do not add
whitespace, which makes the bytes predictable for tests. Receivers must accept any valid JSON
and must ignore keys they do not know, so later revisions of version 1 can add optional keys.

### Hello

The first frame each side sends is a hello. Neither side waits for the other's hello before
sending its own.

```json
{"protocolName":"communicate","version":1}
```

| Key            | Type    | Meaning                                         |
|----------------|---------|-------------------------------------------------|
| `protocolName` | string  | Always `"communicate"`.                         |
| `version`      | integer | Always `1` for this version of the protocol.    |

A receiver must close the connection if:

- the first frame it reads is not a hello,
- `protocolName` is not `"communicate"`,
- `version` is not a version it supports, or
- a second hello arrives.

### Handshake

The handshake is `Noise_XXhfs_P256+MLKEM768_AESGCM_SHA256`. It is the XX pattern of the
[Noise Protocol Framework](https://noiseprotocol.org/noise.html), revision 34, with the
framework's [hybrid forward secrecy](https://github.com/noiseprotocol/noise_hfs_spec) extension:

```
-> e, e1
<- e, ee, ekem1, s, es
-> s, se
```

Those documents define the calculations. This protocol fills in these details:

| Part | Value |
|------|-------|
| Prologue | The ASCII text `communicate 1` |
| Elliptic curve | P-256. Public keys are in the 65-byte uncompressed X9.63 form, and a shared secret is the 32-byte x-coordinate. |
| Key encapsulation | ML-KEM-768 ([FIPS 203](https://csrc.nist.gov/pubs/fips/203/final)). Public keys are 1184 bytes and ciphertexts are 1088 bytes. |
| Cipher | AES-256-GCM with 16-byte tags. The nonce is 4 zero bytes and then the 8-byte big-endian counter. |
| Hash | SHA-256. The protocol name is longer than 32 bytes, so the handshake starts from its hash. |

Each message is the value of one handshake frame:

| Message | From      | Contents                                                           | Payload |
|---------|-----------|--------------------------------------------------------------------|---------|
| 1       | Initiator | `e` (65 bytes), `e1` (1184 bytes)                                  | Empty |
| 2       | Responder | `e` (65), `ekem1` ciphertext (1088 + 16), identity (65 + 16)       | Introduction |
| 3       | Initiator | Identity (65 + 16)                                                 | Introduction |

The payloads of messages 2 and 3 are encrypted JSON objects that introduce the sender:

```json
{"name":"Kitchen iPad"}
```

The initiator sends message 1 straight after its hello.

The keys `e` and `e1` are new for every connection. The identity key `s` belongs to the device,
which keeps it so that others can recognize the device later. An app that doesn't need that can
use a new one each time.

A receiver must close the connection if a public key is not valid or if anything in the
handshake can't be decrypted. Both implementations also close it if the handshake takes more than
10 seconds.

#### What the handshake protects

- Someone who watches the connection can't read the messages or learn the devices' names or
  identities. They can see the devices' addresses, the two hellos, and the size and timing of
  what is sent. Bonjour separately announces the name of a device that accepts connections.
- Changes, repeats, gaps and reordering of anything encrypted are detected.
- Recording a connection and later stealing a device's identity key doesn't help to read it.
- The keys depend on both P-256 and ML-KEM. Someone who records a connection now would have to
  break both to read it later, so a quantum computer that breaks P-256 is not enough.
- Identities are proved with P-256 only. An attacker who already has such a quantum computer
  while the devices are connecting could pretend to be one of them.
- The handshake proves *which key* the other device has, and doesn't say whose device it is. An
  app finds that out by pairing. An app that skips this can be connected to an attacker's device.

### Records

After the handshake, each side has one key for sending and one for receiving. The initiator
sends with the first of the two keys that the framework's `Split()` returns, and the responder
with the second.

Everything after that is a sequence of records:

```
 bytes 0-1        bytes 2 onwards
+----------------+-------------------------------+
|     length     |  ciphertext and 16-byte tag   |
+----------------+-------------------------------+
```

The length is an unsigned 16-bit integer in network byte order (big-endian). It counts the
bytes that follow, including the tag, so a record holds at most 65519 bytes of content. Each
direction counts its records from 0 and uses the count in the nonce. There is no additional
authenticated data.

The contents of the records, joined together in order, are the frames. A record can hold part of
a frame, one frame or several. Both implementations start a new record for each frame.

Keys are used for the whole connection and are not replaced while it is open.

### Pairing

Pairing lets the user decide which devices may connect. The first time two devices meet, the
responder, called the *host* here, shows a six-digit code, and the user types it on the initiator,
called the *client*. Each side then saves the other's identity. After that either device can
connect to the other without a code.

An app either pairs on every connection, before it sends any messages, or not at all. Both devices
must run apps that make the same choice. If they don't, the side that notices sends `refused` with the
reason `notPaired`, so that both apps can report the mistake. The value of a pairing frame is a JSON object of at most
4096 bytes. Its `type` says which other keys it has:

| Type         | From   | Other keys                | Meaning |
|--------------|--------|---------------------------|---------|
| `request`    | Client | `trusted`: boolean, `canEnterCode`: boolean (optional) | Asks to pair. `trusted` says whether the client has saved the host's identity. `canEnterCode` is `false` if nobody can type a code now, and is left out otherwise. |
| `accepted`   | Host   |                           | Each side trusts the other already. Pairing is finished. |
| `codeNeeded` | Host   | `attemptsLeft`: integer   | The host is showing a code. |
| `share`      | Both   | `value`: base64 string    | One side's share, 32 bytes (see Checking a code below). |
| `proof`      | Both   | `value`: base64 string    | One side's proof, 32 bytes. The host's proof finishes pairing. |
| `wrongCode`  | Host   | `attemptsLeft`: integer   | The client's proof was wrong. |
| `refused`    | Both   | `reason`: string          | The sender won't pair. |

When both sides trust each other, pairing takes two frames:

```
client  {"trusted":true,"type":"request"}
host    {"type":"accepted"}
```

Otherwise the host shows a code. In this example the user types a wrong code and then the right one:

```
client  {"trusted":false,"type":"request"}
host    {"attemptsLeft":3,"type":"codeNeeded"}
client  {"type":"share","value":"…"}
host    {"type":"share","value":"…"}
client  {"type":"proof","value":"…"}
host    {"attemptsLeft":2,"type":"wrongCode"}
client  {"type":"share","value":"…"}
host    {"type":"share","value":"…"}
client  {"type":"proof","value":"…"}
host    {"type":"proof","value":"…"}
```

The host can send `refused` at any time after the request. The `reason` is `declined` if the user
turned the request down, `expired` if the code was shown for too long, `unavailable` if the host isn't
accepting new devices, `notTrusted` if a code is needed but `canEnterCode` is `false`, and `notPaired` if
a message arrived before pairing had finished. A client treats a reason that it doesn't know as
`unavailable`.

A client that connects again after a drop sets `canEnterCode` to `false`, because it does so without
asking the user. The host must then not show a code.

A side whose app doesn't pair answers a `request` with `refused` and the reason `notPaired`. That is the
only pairing frame it sends.

A host must:

- send `accepted` only if `trusted` is `true` and it has saved the client's identity,
- refuse, without showing a code, if it can't send `accepted` and `canEnterCode` is `false`,
- make a new random code for each connection,
- count an attempt when the client's share arrives, and not when its proof does,
- close the connection after the third wrong code,
- limit how many wrong codes it accepts from all clients together, and
- send its proof, and save the client's identity, only if the client's proof is right and the
  request hasn't been declined or expired in the meantime.

A client must:

- close the connection if it gets `accepted` from a host that it doesn't trust,
- let the user try at most three codes, whatever `attemptsLeft` says, and
- save the host's identity only if the host's proof is right.

Either side must close the connection if a pairing frame arrives out of order or a message arrives
before pairing has finished. A side that stops pairing says goodbye.

Both implementations accept ten wrong codes in ten minutes from all devices together, let three
devices wait for a code at once, and show a code for five minutes. When a device that is waiting
connects again, its earlier request expires. Each side waits 10 seconds for a reply that doesn't
depend on the user.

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
- a frame is larger than the receiver accepts. Both implementations accept hello and
  handshake values of up to 65535 bytes, pairing values of up to 4096 bytes, header values of up to
  1 MiB and chunk values of up to 16 MiB plus the 4-byte message ID, or
- a header asks for more content than the receiver is willing to accept. Both
  implementations accept up to 256 MiB unless the app sets another limit. The .NET implementation
  can't accept more than just under 2 GiB, the largest array .NET can allocate.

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

Device "A" connects to device "B", sends the text `Hi` without pairing, and says goodbye. This is
everything it writes:

```
01 00 00 00 2a                      hello, 42 bytes
{"protocolName":"communicate","version":1}

05 00 00 04 e1                      handshake message 1, 1249 bytes
e (65 bytes), e1 (1184 bytes)

05 00 00 00 6d                      handshake message 3, 109 bytes
identity (81 bytes), {"name":"A"} (28 bytes), both encrypted

00 4f                               record 0, 79 bytes, which decrypts to:
  02 00 00 00 3a                      header, 58 bytes
  {"contentType":"public.utf8-plain-text","id":1,"length":2}

00 1b                               record 1, 27 bytes, which decrypts to:
  03 00 00 00 06                      chunk, 6 bytes
  00 00 00 01                         message 1
  48 69                               "Hi"

00 15                               record 2, 21 bytes, which decrypts to:
  04 00 00 00 00                      goodbye, 0 bytes
```

The whole exchange is 1548 bytes. Device "A" shuts down its sending half after it has read the
other device's goodbye.

The keys are normally random, so the encrypted bytes are different each time. The file
`testdata/encryption.json` has the exact bytes for one fixed set of keys, and the values to
compare your own implementation with: the handshake messages, the record keys and several code
exchanges. `scripts/make-test-vectors.py` calculates them separately from the Swift and .NET
code. The `pinnedBytes` test in `swift/Tests/CommunicateTests/WireProtocolTests.swift` and the
`A_connection_writes_exactly_the_documented_bytes` test in the .NET library check that a
connection writes them.

### Checking a code

Two devices that meet for the first time can't tell whether an attacker's device is between them.
Pairing rules that out with a code exchange, which checks that both sides know the same code without
revealing it. The four values go in this order:

1. The side where the code was typed sends its share.
2. The side that shows the code sends its share.
3. The typing side sends its proof.
4. The showing side checks that proof, and sends its own only if it is right.

The order matters. If the showing side sent its proof first, an attacker could use it to test
guesses without the showing side noticing. The showing side must count an attempt when the first
share arrives, and must use a new secret number for each attempt.

The method is [CPace](https://datatracker.ietf.org/doc/draft-irtf-cfrg-cpace/) with the details
below, which differ from the draft, so its test vectors don't apply. `HMAC(key, data)` is
HMAC-SHA256, `binding` is the 32-byte handshake hash after message 3, `x(P)` is the 32-byte
x-coordinate of a point, and `\0` is a zero byte.

```
seed      = HMAC(binding, "communicate code generator\0" + code in UTF-8)
G         = the point with an even y-coordinate whose x-coordinate is the first of
            HMAC(seed, 00), HMAC(seed, 01), ... that is on the curve
share     = x(secret number * G)
Z         = x(secret number * the point with the other side's share as its x-coordinate)
key       = HMAC(binding, "communicate code key\0" + Z + typing share + showing share)
proofs    = HMAC(key, "entering") for the typing side
            HMAC(key, "showing")  for the showing side
```

A side must refuse a share that isn't the x-coordinate of a point on the curve. It should try at
least 32 values when it looks for `G`, so that the time it takes doesn't depend on the code.

Because `binding` is different for every connection, an attacker who passes the values between
two connections gets proofs that don't match. Watching an exchange reveals nothing about the
code, and taking part in one tests a single guess. A six-digit code is therefore enough if the
showing side allows only a few attempts.
