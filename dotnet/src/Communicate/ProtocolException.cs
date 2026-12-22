namespace Communicate;

/// <summary>The ways the other side can break the Communicate protocol.</summary>
public enum ProtocolError
{
    /// <summary>The hello's protocol name was not <c>"communicate"</c>.</summary>
    NotCommunicate,
    /// <summary>The other side speaks a protocol version this library does not support.</summary>
    UnsupportedVersion,
    /// <summary>The first frame was not a hello.</summary>
    MissingHello,
    /// <summary>A second hello arrived.</summary>
    UnexpectedHello,
    /// <summary>A frame had a type that the protocol doesn't define.</summary>
    UnknownFrameType,
    /// <summary>A frame's value could not be decoded, or a message's chunks carried more bytes than its header said.</summary>
    MalformedFrame,
    /// <summary>A message was larger than <see cref="Communicator.MaximumMessageSize"/>, or a frame was too large.</summary>
    MessageTooLarge,
    /// <summary>A header used the ID of a message that had not finished arriving.</summary>
    DuplicateMessageId,
    /// <summary>A chunk arrived for an ID that had no header.</summary>
    ChunkWithoutHeader,
    /// <summary>The other side's stream ended before it said goodbye.</summary>
    EndedWithoutGoodbye,
    /// <summary>Something that arrived could not be decrypted. It was changed on the way, or it was encrypted with other keys.</summary>
    DecryptionFailed,
    /// <summary>The other side didn't finish the handshake in time.</summary>
    HandshakeTimedOut,
    /// <summary>
    /// The other device pairs and this one doesn't. Its app uses <see cref="PairingHost"/> or
    /// <see cref="Connection.PairAsync"/>, so this app has to use the other one.
    /// </summary>
    UnexpectedPairing,
}

/// <summary>
/// The other side broke the Communicate protocol. A connection that throws this exception
/// cannot be used again.
/// </summary>
public sealed class ProtocolException : Exception
{
    /// <summary>Creates an exception for <paramref name="error"/>.</summary>
    /// <param name="error">What went wrong.</param>
    /// <param name="value">The version, frame type or message ID involved, if any.</param>
    public ProtocolException(ProtocolError error, long? value = null)
        : base(Describe(error, value))
    {
        Error = error;
        Value = value;
    }

    /// <summary>What went wrong.</summary>
    public ProtocolError Error { get; }

    /// <summary>The version, frame type or message ID involved, if any.</summary>
    public long? Value { get; }

    private static string Describe(ProtocolError error, long? value) => error switch
    {
        ProtocolError.NotCommunicate => "The other device is not running Communicate.",
        ProtocolError.UnsupportedVersion => $"The other device uses Communicate protocol version {value}, but this device uses version {WireProtocol.Version}.",
        ProtocolError.MissingHello => "The other device did not introduce itself.",
        ProtocolError.UnexpectedHello => "The other device introduced itself twice.",
        ProtocolError.UnknownFrameType => $"The other device sent a frame of unknown type {value}.",
        ProtocolError.MalformedFrame => "The other device sent a frame that could not be read.",
        ProtocolError.MessageTooLarge => "The other device tried to send a message that is too large.",
        ProtocolError.DuplicateMessageId => $"The other device reused message number {value} before finishing it.",
        ProtocolError.ChunkWithoutHeader => $"The other device sent content for message {value} before starting it.",
        ProtocolError.EndedWithoutGoodbye => "The connection ended without the other device saying goodbye.",
        ProtocolError.DecryptionFailed => "The connection was closed because something changed the encrypted data on its way here.",
        ProtocolError.HandshakeTimedOut => "The other device didn't answer in time.",
        ProtocolError.UnexpectedPairing => "The other device needs to pair, but this app doesn't.",
        _ => error.ToString(),
    };
}
