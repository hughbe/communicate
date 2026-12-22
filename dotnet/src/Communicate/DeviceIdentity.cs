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
/// Use the same identity each time the app runs. <see cref="LoadOrCreate"/> creates one the first
/// time and keeps it in a file. An identity made with the constructor lasts only as long as you
/// keep it.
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

    /// <summary>The identity saved in the file at <paramref name="path"/>. The first call creates it.</summary>
    /// <remarks>
    /// The file isn't encrypted. Keep it in a folder that only the user can read, such as their app
    /// data folder. On systems other than Windows, only the user can read the file itself. To protect
    /// it in another way, save <see cref="SecretRepresentation"/> yourself.
    /// </remarks>
    /// <exception cref="CryptographicException">The file doesn't hold an identity.</exception>
    /// <exception cref="IOException">The file couldn't be read or written.</exception>
    public static DeviceIdentity LoadOrCreate(string path)
    {
        ArgumentException.ThrowIfNullOrEmpty(path);
        if (File.Exists(path))
        {
            return Load(path);
        }
        var identity = new DeviceIdentity();
        Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(path))!);
        // Writing to another file first means that a crash can't leave half an identity.
        var unfinished = $"{path}.{Guid.NewGuid():N}.tmp";
        try
        {
            var options = new FileStreamOptions { Mode = FileMode.CreateNew, Access = FileAccess.Write };
            if (!OperatingSystem.IsWindows())
            {
                options.UnixCreateMode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
            }
            using (var file = new FileStream(unfinished, options))
            {
                file.Write(identity.secret);
            }
            if (OperatingSystem.IsWindows())
            {
                File.Move(unfinished, path);
            }
            else
            {
                try
                {
                    // Moving would replace a file that was created since the check. This fails instead.
                    File.CreateHardLink(path, unfinished);
                }
                catch (Exception exception) when (exception is IOException or UnauthorizedAccessException)
                {
                    if (File.Exists(path))
                    {
                        throw;
                    }
                    // Some disks don't have hard links.
                    File.Move(unfinished, path);
                }
            }
            return identity;
        }
        catch (IOException) when (File.Exists(path))
        {
            // Another part of the app has just created it.
            return Load(path);
        }
        finally
        {
            File.Delete(unfinished);
        }
    }

    /// <summary>Reads the identity in a file, and waits up to a second if the file is locked.</summary>
    /// <remarks>
    /// Windows can lock the file for a moment while another part of the app creates it, or while a
    /// virus scanner reads it.
    /// </remarks>
    private static DeviceIdentity Load(string path)
    {
        for (var attempt = 1; ; attempt++)
        {
            try
            {
                return FromSecretRepresentation(File.ReadAllBytes(path));
            }
            catch (IOException exception) when (attempt < 100 && exception is not (FileNotFoundException or DirectoryNotFoundException))
            {
                Thread.Sleep(10);
            }
        }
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
public sealed record RemoteDevice
{
    /// <summary>Describes a device.</summary>
    /// <param name="name">The name the device gave, which is made safe to show.</param>
    /// <param name="identity">The public key that the device proved to have.</param>
    public RemoteDevice(string name, PublicIdentity identity)
    {
        ArgumentNullException.ThrowIfNull(name);
        Name = DeviceName.MakeSafe(name);
        Identity = identity;
    }

    /// <summary>
    /// The name the device gave, on one line and cut to 64 characters, so that it is safe to show.
    /// Any device can claim any name.
    /// </summary>
    public string Name { get; }

    /// <summary>The public key that the device proved to have.</summary>
    public PublicIdentity Identity { get; }
}

internal static class DeviceName
{
    /// <summary>Puts a name that another device sent on one line and cuts it to 64 characters.</summary>
    public static string MakeSafe(string name)
    {
        var visible = new StringBuilder();
        foreach (var rune in name.EnumerateRunes())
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
        return shown.TrimEnd() is { Length: > 0 } safe ? safe : "Unnamed device";
    }
}
