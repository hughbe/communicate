using System.Buffers.Binary;
using System.Text.Json;

namespace Communicate;

/// <summary>The state of a message that has started to arrive.</summary>
/// <param name="Id">The message's ID, from its header.</param>
/// <param name="ContentType">The type of the content that is arriving.</param>
/// <param name="Name">The name from the message's header, such as a file name.</param>
/// <param name="ReceivedBytes">The number of content bytes received so far.</param>
/// <param name="TotalBytes">The number of content bytes the message has in all.</param>
public sealed record Transfer(uint Id, string ContentType, string? Name, long ReceivedBytes, long TotalBytes)
{
    /// <summary>The fraction received, from 0 to 1.</summary>
    public double FractionCompleted => TotalBytes == 0 ? 1 : (double)ReceivedBytes / TotalBytes;
}

/// <summary>
/// Reassembles messages from header and chunk frames.
/// </summary>
/// <remarks>
/// <see cref="Connection"/> uses one per connection. It is a separate type so it can be tested
/// without a network. It is not thread-safe.
/// </remarks>
public sealed class MessageAssembler
{
    private readonly Dictionary<uint, Pending> pending = [];

    /// <summary>
    /// The default for <see cref="MaximumContentLength"/>. It is also the maximum, because a
    /// message's content is held in one array.
    /// </summary>
    public const long DefaultMaximumContentLength = 0x7FFFFFC7; // Array.MaxLength

    /// <summary>The largest message content this side accepts, in bytes.</summary>
    public long MaximumContentLength { get; init; } = DefaultMaximumContentLength;

    /// <summary>
    /// Adds a header or chunk frame. Returns the finished message when the frame completes one,
    /// and otherwise returns <see langword="null"/> and sets <paramref name="progress"/>.
    /// </summary>
    /// <exception cref="ProtocolException">The frame breaks the protocol.</exception>
    public Message? Add(FrameType type, ReadOnlySpan<byte> value, out Transfer? progress)
    {
        progress = null;
        switch (type)
        {
            case FrameType.Header:
                {
                    var header = DecodeHeader(value);
                    if (header.Length < 0 || header.Length > Math.Min(MaximumContentLength, Array.MaxLength))
                    {
                        throw new ProtocolException(ProtocolError.MessageTooLarge);
                    }
                    if (!pending.TryAdd(header.Id, new Pending(header)))
                    {
                        throw new ProtocolException(ProtocolError.DuplicateMessageId, header.Id);
                    }
                    return CompleteIfDone(header.Id, out progress);
                }
            case FrameType.Chunk:
                {
                    if (value.Length < 4)
                    {
                        throw new ProtocolException(ProtocolError.MalformedFrame);
                    }
                    var id = BinaryPrimitives.ReadUInt32BigEndian(value);
                    if (!pending.TryGetValue(id, out var entry))
                    {
                        throw new ProtocolException(ProtocolError.ChunkWithoutHeader, id);
                    }
                    entry.Append(value[4..]);
                    return CompleteIfDone(id, out progress);
                }
            case FrameType.Hello:
                throw new ProtocolException(ProtocolError.UnexpectedHello);
            case FrameType.Pairing:
                throw new ProtocolException(ProtocolError.UnexpectedPairing);
            default:
                throw new ProtocolException(ProtocolError.MalformedFrame);
        }
    }

    private static MessageHeader DecodeHeader(ReadOnlySpan<byte> value)
    {
        try
        {
            var header = JsonSerializer.Deserialize(value, ProtocolJsonContext.Default.MessageHeader);
            if (header is null || string.IsNullOrEmpty(header.ContentType))
            {
                throw new ProtocolException(ProtocolError.MalformedFrame);
            }
            return header;
        }
        catch (JsonException)
        {
            throw new ProtocolException(ProtocolError.MalformedFrame);
        }
    }

    private Message? CompleteIfDone(uint id, out Transfer? progress)
    {
        var entry = pending[id];
        if (entry.Count < entry.Header.Length)
        {
            progress = new Transfer(id, entry.Header.ContentType, entry.Header.Name, entry.Count, entry.Header.Length);
            return null;
        }
        pending.Remove(id);
        progress = null;
        var metadata = entry.Header.Metadata is { } values ? new Dictionary<string, string>(values) : null;
        return new Message(entry.Header.ContentType, entry.Content(), entry.Header.Name, metadata);
    }

    private sealed class Pending(MessageHeader header)
    {
        // Starts with room for one chunk and grows as content arrives, so a header alone cannot
        // make this side use much memory.
        private byte[] buffer = new byte[Math.Min(header.Length, WireProtocol.ChunkSize)];

        public MessageHeader Header { get; } = header;

        public int Count { get; private set; }

        public void Append(ReadOnlySpan<byte> data)
        {
            if (Count + (long)data.Length > Header.Length)
            {
                throw new ProtocolException(ProtocolError.MalformedFrame);
            }
            if (Count + data.Length > buffer.Length)
            {
                Array.Resize(ref buffer, (int)Math.Min(Header.Length, Math.Max(buffer.Length * 2L, Count + data.Length)));
            }
            data.CopyTo(buffer.AsSpan(Count));
            Count += data.Length;
        }

        public ReadOnlyMemory<byte> Content() => buffer.AsMemory(0, Count);
    }
}
