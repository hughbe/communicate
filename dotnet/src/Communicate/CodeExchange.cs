using System.Security.Cryptography;
using System.Text;

namespace Communicate;

/// <summary>Which side of a <see cref="CodeExchange"/> a device is on.</summary>
public enum CodeExchangeRole
{
    /// <summary>The user typed the code on this device.</summary>
    TypesCode,
    /// <summary>This device shows the code.</summary>
    ShowsCode,
}

/// <summary>
/// Checks that the person using both devices typed the code from one into the other, without
/// revealing the code.
/// </summary>
/// <remarks>
/// <para>
/// Most apps should use <see cref="PairingHost"/> and <see cref="Connection.PairAsync"/>, which do
/// everything described here. Use a code exchange only if your app needs to pair in another way.
/// </para>
/// <para>
/// A <see cref="Connection"/> is always encrypted, but the first time two devices meet, neither
/// knows whether it reached the right one. Another device could be in between, connected to
/// both. To rule that out, show a short random code on one device and ask the user to type it on
/// the other. Then each side makes an exchange with
/// <see cref="Connection.CreateCodeExchange"/> and they swap four values in messages:
/// </para>
/// <list type="number">
/// <item>The side where the code was typed sends its <see cref="Share"/>.</item>
/// <item>The side that shows the code sends its <see cref="Share"/>.</item>
/// <item>The typing side calls <see cref="CreateProof"/> with the other share and sends <see cref="CodeProof.Value"/>.</item>
/// <item>The showing side checks that value with <see cref="CodeProof.Matches"/>. Only if it
/// matches does it send its own <see cref="CodeProof.Value"/>, which the typing side checks in
/// the same way.</item>
/// </list>
/// <para>
/// If both checks succeed, each side can save the other's <see cref="PublicIdentity"/> and
/// doesn't need a code next time.
/// </para>
/// <para>
/// An attacker learns nothing from watching, and can test only one guess in each exchange. So use
/// a new exchange for every try, allow only a few tries for a code, and limit how many codes can
/// be tried in total. The order of the steps matters: the showing side must not send its proof
/// first, because that would let an attacker test a guess without being counted.
/// </para>
/// </remarks>
public sealed class CodeExchange
{
    private readonly byte[] binding;
    private readonly byte[] secret;
    private readonly byte[] share;
    private readonly CodeExchangeRole role;

    internal CodeExchange(string code, CodeExchangeRole role, byte[] binding, byte[]? secret = null)
    {
        this.role = role;
        this.binding = binding;
        this.secret = secret ?? P256.NewPrivateKey();
        share = P256.SharedSecret(this.secret, Generator(code, binding));
    }

    /// <summary>The value to send to the other side first. It says nothing about the code.</summary>
    public ReadOnlyMemory<byte> Share => share;

    /// <summary>Combines the other side's <see cref="Share"/> with this one.</summary>
    /// <exception cref="CryptographicException"><paramref name="otherShare"/> is not a share.</exception>
    public CodeProof CreateProof(ReadOnlySpan<byte> otherShare)
    {
        var point = P256.PointFromX(otherShare) ?? throw new CryptographicException("The value isn't part of a code exchange.");
        var shared = P256.SharedSecret(secret, point);
        byte[] shares = role == CodeExchangeRole.TypesCode ? [.. share, .. otherShare] : [.. otherShare, .. share];
        return new CodeProof(P256.Hmac(binding, [.. "communicate code key\0"u8, .. shared, .. shares]), role);
    }

    /// <summary>A point on the curve that depends on the code and the connection.</summary>
    internal static byte[] Generator(string code, byte[] binding)
    {
        var seed = P256.Hmac(binding, [.. "communicate code generator\0"u8, .. Encoding.UTF8.GetBytes(code)]);
        byte[]? generator = null;
        for (var counter = 0; counter < 256; counter++)
        {
            var candidate = P256.PointFromX(P256.Hmac(seed, [(byte)counter]));
            generator ??= candidate;
            // About half of all values are on the curve. Always trying 32 keeps the time from
            // depending on the code.
            if (counter >= 31 && generator is not null)
            {
                return generator;
            }
        }
        throw new CryptographicException("No generator was found.");
    }
}

/// <summary>One side's evidence that it knows the code.</summary>
public sealed class CodeProof
{
    private readonly byte[] value;
    private readonly byte[] expected;

    internal CodeProof(byte[] key, CodeExchangeRole role)
    {
        var typing = P256.Hmac(key, "entering"u8);
        var showing = P256.Hmac(key, "showing"u8);
        (value, expected) = role == CodeExchangeRole.TypesCode ? (typing, showing) : (showing, typing);
    }

    /// <summary>The value to send to the other side.</summary>
    public ReadOnlyMemory<byte> Value => value;

    /// <summary>
    /// Whether <paramref name="otherValue"/> proves that the other side knows the same code and is
    /// at the other end of the same connection.
    /// </summary>
    public bool Matches(ReadOnlySpan<byte> otherValue) => CryptographicOperations.FixedTimeEquals(otherValue, expected);
}
