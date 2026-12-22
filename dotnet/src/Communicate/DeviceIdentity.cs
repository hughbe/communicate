using System.Globalization;
using System.Security.Cryptography;
using System.Text;

namespace Communicate;

/// <summary>The secret key that proves who a device is.</summary>
/// <remarks>
/// <para>
/// Each side of a <see cref="Connection"/> proves that it holds the key for its
/// <see cref="PublicIdentity"/>. To recognize a device later, save its public identity after
/// checking who it belongs to. Pairing with a <see cref="PairingHost"/> does both.
/// </para>
/// <para>
/// Use the same identity each time the app runs. Save <see cref="SecretRepresentation"/> the
/// first time, protected with <c>ProtectedData</c> or the Windows credential store, and pass it
/// to <see cref="FromSecretRepresentation"/> after that.
/// </para>
/// </remarks>
public sealed class DeviceIdentity
{
    private readonly byte[] secret;

    private DeviceIdentity(byte[] secret)
    {
        this.secret = secret;
        PublicIdentity = PublicIdentity.FromRawRepresentation(secret.AsSpan(0, P256.PublicKeyLength));
    }

    /// <summary>Creates a new random identity.</summary>
    public DeviceIdentity()
        : this(P256.NewPrivateKey())
    {
    }

    /// <summary>Creates an identity from the bytes of <see cref="SecretRepresentation"/>.</summary>
    /// <exception cref="CryptographicException">The bytes are not a P-256 private key.</exception>
    public static DeviceIdentity FromSecretRepresentation(ReadOnlySpan<byte> secretRepresentation)
    {
        if (secretRepresentation.Length != P256.PrivateKeyLength)
        {
            throw new CryptographicException("The identity has the wrong length.");
        }
        return new DeviceIdentity(secretRepresentation.ToArray());
    }

    /// <summary>
    /// The secret key in X9.63 form, which is 97 bytes. Anyone who has it can pretend to be this
    /// device, so keep it somewhere safe.
    /// </summary>
    public byte[] SecretRepresentation => (byte[])secret.Clone();

    /// <summary>The half of the identity that other devices see. It isn't secret.</summary>
    public PublicIdentity PublicIdentity { get; }

    internal ReadOnlySpan<byte> Secret => secret;
}

/// <summary>
/// A device's public key, which stays the same for as long as the device keeps its
/// <see cref="DeviceIdentity"/>.
/// </summary>
/// <remarks>
/// Two connections with equal public identities reached the same device. The identity alone
/// doesn't say whose device that is. Pair with the device to find out, and keep it in
/// <see cref="TrustedDevices"/> to recognize it later.
/// </remarks>
public sealed class PublicIdentity : IEquatable<PublicIdentity>
{
    private readonly byte[] key;

    private PublicIdentity(byte[] key) => this.key = key;

    /// <summary>Creates a public identity from the bytes of <see cref="RawRepresentation"/>.</summary>
    /// <exception cref="CryptographicException">The bytes are not a P-256 public key.</exception>
    public static PublicIdentity FromRawRepresentation(ReadOnlySpan<byte> rawRepresentation)
    {
        P256.CheckPublicKey(rawRepresentation);
        return new PublicIdentity(rawRepresentation.ToArray());
    }

    /// <summary>The public key in X9.63 form, which is 65 bytes.</summary>
    public ReadOnlyMemory<byte> RawRepresentation => key;

    /// <inheritdoc/>
    public bool Equals(PublicIdentity? other) => other is not null && key.AsSpan().SequenceEqual(other.key);

    /// <inheritdoc/>
    public override bool Equals(object? obj) => Equals(obj as PublicIdentity);

    /// <inheritdoc/>
    public override int GetHashCode() => BitConverter.ToInt32(key, 1);

    /// <summary>
    /// The first eight bytes of the key's SHA-256 hash in hexadecimal, for logs. It is too short
    /// for deciding whether to trust a device.
    /// </summary>
#pragma warning disable CA1308 // The Swift library writes lowercase digits too.
    public override string ToString() => Convert.ToHexString(SHA256.HashData(key).AsSpan(0, 8)).ToLowerInvariant();
#pragma warning restore CA1308
}

/// <summary>The device at the other end of a connection.</summary>
/// <param name="Name">The name the device gave. Any device can claim any name.</param>
/// <param name="Identity">The public key that the device proved to have.</param>
public sealed record RemoteDevice(string Name, PublicIdentity Identity)
{
    /// <summary>
    /// The name on one line and cut to 64 characters. A device can send any text as its name, so show
    /// this and not <see cref="Name"/>.
    /// </summary>
    public string DisplayName
    {
        get
        {
            var visible = new StringBuilder();
            foreach (var rune in Name.EnumerateRunes())
            {
                // Characters that reverse the direction of text can disguise a name. The joiner that
                // some emoji need is in the same category.
                var isHidden = Rune.GetUnicodeCategory(rune) switch
                {
                    UnicodeCategory.Control or UnicodeCategory.LineSeparator or UnicodeCategory.ParagraphSeparator => true,
                    UnicodeCategory.Format => rune.Value != 0x200D,
                    _ => false,
                };
                visible.Append(isHidden ? " " : rune.ToString());
            }
            var line = string.Join(' ', visible.ToString().Split(' ', StringSplitOptions.RemoveEmptyEntries));
            var characters = new StringInfo(line);
            var shown = characters.LengthInTextElements > 64 ? characters.SubstringByTextElements(0, 64) : line;
            return shown.TrimEnd() is { Length: > 0 } name ? name : "Unnamed device";
        }
    }
}
