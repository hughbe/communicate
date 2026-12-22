using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Communicate;

/// <summary>The numbers that both sides of pairing use.</summary>
public static class Pairing
{
    /// <summary>The number of digits in a code.</summary>
    public const int CodeLength = 6;

    /// <summary>How many codes the user can try before the devices have to connect again.</summary>
    public const int AttemptsPerCode = 3;

    /// <summary>How long each side waits for an answer that doesn't depend on the user.</summary>
    internal static readonly TimeSpan ReplyTimeout = TimeSpan.FromSeconds(10);

    /// <summary>How long a device that is refused has to read the reason.</summary>
    internal static readonly TimeSpan ClosingTimeout = TimeSpan.FromSeconds(2);

    /// <summary>The digits in what the user typed, as the digits 0 to 9. Leaves out spaces and dashes.</summary>
    internal static string Digits(string typed)
    {
        ArgumentNullException.ThrowIfNull(typed);
        return string.Concat(typed.Select(CharUnicodeInfo.GetDecimalDigitValue).Where(digit => digit >= 0));
    }
}

/// <summary>Why two devices didn't pair.</summary>
public enum PairingError
{
    /// <summary>The user of the device that showed the code turned the request down.</summary>
    Declined,
    /// <summary>The device isn't accepting new devices now. It may have seen too many wrong codes, or too many devices are waiting.</summary>
    Unavailable,
    /// <summary>The code was on screen for too long before the right one was typed.</summary>
    Expired,
    /// <summary>The last code the user could try was wrong too.</summary>
    TooManyWrongCodes,
    /// <summary>The other device accepted the code but couldn't prove that it knew it. It may be pretending to be the device that shows the code.</summary>
    Unverified,
    /// <summary>The other device closed the connection before pairing finished.</summary>
    Stopped,
    /// <summary>The other device's app doesn't pair. It must use <see cref="PairingHost"/> or <see cref="Connection.PairAsync"/> too.</summary>
    NotPaired,
    /// <summary>The device that was connected to no longer trusts the other one, whose user wasn't there to type a code.</summary>
    NotTrusted,
}

/// <summary>Two devices didn't pair. The connection can't be used.</summary>
public sealed class PairingException : Exception
{
    /// <summary>Creates an exception for <paramref name="error"/>.</summary>
    public PairingException(PairingError error)
        : base(Describe(error)) => Error = error;

    /// <summary>What went wrong.</summary>
    public PairingError Error { get; }

    private static string Describe(PairingError error) => error switch
    {
        PairingError.Declined => "The other device declined to pair.",
        PairingError.Unavailable => "The other device isn't accepting new devices right now. Try again in a few minutes.",
        PairingError.Expired => "The code wasn't entered in time. Connect again to get a new code.",
        PairingError.TooManyWrongCodes => "The code was wrong too many times. Connect again to get a new code.",
        PairingError.Unverified => "The other device couldn't prove that it showed the code, so it may not be the device you expected.",
        PairingError.Stopped => "The other device stopped pairing.",
        PairingError.NotPaired => "The other device's app doesn't pair with this one.",
        PairingError.NotTrusted => "The devices no longer trust each other, so they have to be paired again.",
        _ => error.ToString(),
    };
}

/// <summary>Asks the app for the code that the other device is showing.</summary>
/// <param name="Device">The device that shows the code. Its name isn't verified until the code has been checked.</param>
/// <param name="AttemptsLeft">How many codes the user can still try, counting this one.</param>
/// <param name="IsRetry">Whether the user has just typed a wrong code.</param>
public sealed record CodeRequest(RemoteDevice Device, int AttemptsLeft, bool IsRetry);

/// <summary>The value of a pairing frame. Protocol.md describes the order they are sent in.</summary>
/// <remarks>Properties are declared in alphabetical order so the JSON keys come out sorted.</remarks>
internal sealed record PairingMessage
{
    public const string Request = "request";
    public const string Accepted = "accepted";
    public const string CodeNeeded = "codeNeeded";
    public const string Share = "share";
    public const string Proof = "proof";
    public const string WrongCode = "wrongCode";
    public const string Refused = "refused";

    [JsonPropertyName("attemptsLeft")]
    public int? AttemptsLeft { get; init; }

    /// <summary>False if nobody can type a code on the client now. It is left out otherwise.</summary>
    [JsonPropertyName("canEnterCode")]
    public bool? CanEnterCode { get; init; }

    [JsonPropertyName("reason")]
    public string? Reason { get; init; }

    [JsonPropertyName("trusted")]
    public bool? Trusted { get; init; }

    [JsonPropertyName("type")]
    public required string Type { get; init; }

    [JsonPropertyName("value")]
    public byte[]? Value { get; init; }

    public static PairingMessage Refuse(PairingError reason) => new()
    {
        Type = Refused,
        Reason = reason switch
        {
            PairingError.Declined => "declined",
            PairingError.Expired => "expired",
            PairingError.NotTrusted => "notTrusted",
            PairingError.NotPaired => "notPaired",
            _ => "unavailable",
        },
    };

    public byte[] Encode() => JsonSerializer.SerializeToUtf8Bytes(this, ProtocolJsonContext.Default.PairingMessage);

    /// <summary>Reads a message and checks that it has what its type needs.</summary>
    /// <exception cref="PairingException">The other side refused to pair.</exception>
    public static PairingMessage Decode(ReadOnlySpan<byte> value)
    {
        PairingMessage? message;
        try
        {
            message = JsonSerializer.Deserialize(value, ProtocolJsonContext.Default.PairingMessage);
        }
        catch (JsonException)
        {
            message = null;
        }
        return message switch
        {
            { Type: Refused } => throw new PairingException(message.Reason switch
            {
                "declined" => PairingError.Declined,
                "expired" => PairingError.Expired,
                "notTrusted" => PairingError.NotTrusted,
                "notPaired" => PairingError.NotPaired,
                // A later version may add reasons.
                _ => PairingError.Unavailable,
            }),
            { Type: Accepted }
                or { Type: Request, Trusted: not null }
                or { Type: CodeNeeded or WrongCode, AttemptsLeft: not null }
                or { Type: Share or Proof, Value: not null } => message,
            _ => throw new ProtocolException(ProtocolError.MalformedFrame),
        };
    }

    /// <summary>The value of a message that must have the given type.</summary>
    public byte[] ValueOf(string type) => Type == type ? Value! : throw new ProtocolException(ProtocolError.MalformedFrame);
}
