using System.Buffers.Binary;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Communicate;

/// <summary>The type byte at the start of each frame.</summary>
public enum FrameType : byte
{
    /// <summary>Names the protocol. Always the first frame on a connection.</summary>
    Hello = 1,
    /// <summary>Starts a message.</summary>
    Header = 2,
    /// <summary>Carries part of a message's content.</summary>
    Chunk = 3,
    /// <summary>Says the sender has nothing more to send.</summary>
    Goodbye = 4,
    /// <summary>Carries a handshake message.</summary>
    Handshake = 5,
    /// <summary>Carries one step of pairing.</summary>
    Pairing = 6,
}

/// <summary>
/// Constants and encoding for version 1 of the Communicate protocol.
/// </summary>
/// <remarks>
/// <c>swift/Sources/Communicate/Communicate.docc/Protocol.md</c> in the repository is the full
/// specification. <see cref="Connection"/> and <see cref="Communicator"/> handle the protocol
/// for you, so you only need this class to write tests or to inspect frames.
/// </remarks>
public static class WireProtocol
{
    /// <summary>The protocol version this library speaks.</summary>
    public const int Version = 1;

    /// <summary>The protocol name every hello carries.</summary>
    public const string ProtocolName = "communicate";

    /// <summary>The largest number of content bytes a sender puts in one chunk frame.</summary>
    public const int ChunkSize = 256 * 1024;

    /// <summary>The largest header frame a receiver accepts.</summary>
    public const int MaximumHeaderSize = 1 << 20;

    /// <summary>The largest chunk frame a receiver accepts, including the message ID.</summary>
    public const int MaximumChunkSize = (16 << 20) + 4;

    /// <summary>The size of the type and length that start every frame.</summary>
    public const int FramePrefixLength = 5;

    /// <summary>The largest pairing frame a receiver accepts.</summary>
    public const int MaximumPairingSize = 4096;

    /// <summary>The largest hello or handshake frame a receiver accepts.</summary>
    public const int MaximumHandshakeSize = 65_535;

    /// <summary>The most frame bytes that fit in one encrypted record.</summary>
    internal const int MaximumRecordContent = 65_535 - NoiseCipher.TagLength;

    /// <summary>How long a connection waits for the other side to finish the handshake.</summary>
    internal static readonly TimeSpan HandshakeTimeout = TimeSpan.FromSeconds(10);

    /// <summary>Both sides mix this into the handshake, which fails if they disagree about it.</summary>
    internal static ReadOnlySpan<byte> Prologue => "communicate 1"u8;

    /// <summary>Writes a frame's type and big-endian length into <paramref name="destination"/>.</summary>
    public static void WriteFramePrefix(Span<byte> destination, FrameType type, int length)
    {
        destination[0] = (byte)type;
        BinaryPrimitives.WriteUInt32BigEndian(destination[1..], checked((uint)length));
    }

    /// <summary>Encodes a whole frame, prefix and value.</summary>
    public static byte[] EncodeFrame(FrameType type, ReadOnlySpan<byte> value)
    {
        var frame = new byte[FramePrefixLength + value.Length];
        WriteFramePrefix(frame, type, value.Length);
        value.CopyTo(frame.AsSpan(FramePrefixLength));
        return frame;
    }

    /// <summary>The value of a hello frame.</summary>
    public static byte[] EncodeHello(Hello hello) => JsonSerializer.SerializeToUtf8Bytes(hello, ProtocolJsonContext.Default.Hello);

    /// <summary>The value of the header frame that starts <paramref name="message"/>.</summary>
    public static byte[] EncodeHeader(Message message, uint id) =>
        JsonSerializer.SerializeToUtf8Bytes(new MessageHeader(id, message), ProtocolJsonContext.Default.MessageHeader);

    /// <summary>
    /// The frames that send <paramref name="message"/> with the given ID, in order: one header and
    /// then as many chunks as the content needs.
    /// </summary>
    public static IEnumerable<(FrameType Type, byte[] Value)> EncodeMessage(Message message, uint id)
    {
        yield return (FrameType.Header, EncodeHeader(message, id));
        for (var offset = 0; offset < message.Content.Length; offset += ChunkSize)
        {
            var part = message.Content.Slice(offset, Math.Min(ChunkSize, message.Content.Length - offset));
            var value = new byte[4 + part.Length];
            BinaryPrimitives.WriteUInt32BigEndian(value, id);
            part.Span.CopyTo(value.AsSpan(4));
            yield return (FrameType.Chunk, value);
        }
    }

    /// <summary>Checks that a hello comes from the same version of this protocol.</summary>
    /// <exception cref="ProtocolException">The value is not a valid hello for this protocol version.</exception>
    internal static void CheckHello(ReadOnlySpan<byte> value)
    {
        Hello? hello;
        try
        {
            hello = JsonSerializer.Deserialize(value, ProtocolJsonContext.Default.Hello);
        }
        catch (JsonException)
        {
            throw new ProtocolException(ProtocolError.MalformedFrame);
        }
        if (hello?.ProtocolName is null)
        {
            throw new ProtocolException(ProtocolError.MalformedFrame);
        }
        if (hello.ProtocolName != ProtocolName)
        {
            throw new ProtocolException(ProtocolError.NotCommunicate);
        }
        if (hello.Version != Version)
        {
            throw new ProtocolException(ProtocolError.UnsupportedVersion, hello.Version);
        }
    }

    /// <summary>Reads a frame's prefix and checks that this side accepts such a frame.</summary>
    internal static (FrameType Type, int Length) ReadFramePrefix(ReadOnlySpan<byte> prefix)
    {
        var type = (FrameType)prefix[0];
        var length = BinaryPrimitives.ReadUInt32BigEndian(prefix[1..]);
        var limit = type switch
        {
            FrameType.Hello or FrameType.Handshake => MaximumHandshakeSize,
            FrameType.Header or FrameType.Goodbye => MaximumHeaderSize,
            FrameType.Chunk => MaximumChunkSize,
            FrameType.Pairing => MaximumPairingSize,
            _ => throw new ProtocolException(ProtocolError.UnknownFrameType, prefix[0]),
        };
        return length <= limit ? (type, (int)length) : throw new ProtocolException(ProtocolError.MessageTooLarge);
    }
}

/// <summary>The first frame each side sends.</summary>
public sealed record Hello
{
    /// <summary>Always <c>"communicate"</c>. Lets a receiver reject connections from other protocols.</summary>
    [JsonPropertyName("protocolName")]
    public string ProtocolName { get; init; } = WireProtocol.ProtocolName;

    /// <summary>The sender's protocol version.</summary>
    [JsonPropertyName("version")]
    public int Version { get; init; } = WireProtocol.Version;
}

/// <summary>What each side says about itself inside the handshake, encrypted.</summary>
/// <param name="Name">The sender's name, such as the computer name.</param>
internal sealed record Introduction([property: JsonPropertyName("name")] string Name);

/// <summary>The value of the frame that starts a message.</summary>
/// <remarks>Properties are declared in alphabetical order so the JSON keys come out sorted.</remarks>
public sealed record MessageHeader
{
    /// <summary>Creates an empty header, for JSON deserialization.</summary>
    public MessageHeader()
    {
    }

    /// <summary>Creates the header for <paramref name="message"/>, sent with the given ID.</summary>
    public MessageHeader(uint id, Message message)
    {
        ContentType = message.ContentType;
        Id = id;
        Length = message.Content.Length;
        Metadata = message.Metadata.Count == 0 ? null : new SortedDictionary<string, string>(message.Metadata.ToDictionary(), StringComparer.Ordinal);
        Name = message.Name;
    }

    /// <summary>A uniform type identifier, such as <c>public.png</c>.</summary>
    [JsonPropertyName("contentType")]
    public string ContentType { get; init; } = "";

    /// <summary>Identifies the message among the sender's messages on this connection. Chunks of the message carry it.</summary>
    [JsonPropertyName("id")]
    public uint Id { get; init; }

    /// <summary>The number of content bytes that follow in chunks.</summary>
    [JsonPropertyName("length")]
    public long Length { get; init; }

    /// <summary>App-defined key-value pairs, or <see langword="null"/> when there are none.</summary>
    [JsonPropertyName("metadata")]
    public IDictionary<string, string>? Metadata { get; init; }

    /// <summary>A name for the content, such as a file name.</summary>
    [JsonPropertyName("name")]
    public string? Name { get; init; }
}

/// <summary>Source-generated JSON serialization for the protocol's own types.</summary>
[JsonSourceGenerationOptions(DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull)]
[JsonSerializable(typeof(Hello))]
[JsonSerializable(typeof(Introduction))]
[JsonSerializable(typeof(MessageHeader))]
[JsonSerializable(typeof(PairingMessage))]
internal sealed partial class ProtocolJsonContext : JsonSerializerContext;
