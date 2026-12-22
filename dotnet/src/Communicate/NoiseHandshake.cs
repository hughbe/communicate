using System.Buffers.Binary;
using System.Security.Cryptography;

namespace Communicate;

/// <summary>
/// Encrypts or decrypts a sequence of values with AES-256-GCM, counting a nonce up from 0 so that
/// no nonce is used twice and values can't be repeated, dropped or reordered.
/// </summary>
internal sealed class NoiseCipher(ReadOnlySpan<byte> key) : IDisposable
{
    public const int TagLength = 16;

    private readonly AesGcm aes = new(key, TagLength);
    private ulong count;

    /// <summary>Writes the ciphertext and then its tag into <paramref name="destination"/>.</summary>
    public void Seal(ReadOnlySpan<byte> plaintext, Span<byte> destination, ReadOnlySpan<byte> additional = default)
    {
        Span<byte> nonce = stackalloc byte[12];
        NextNonce(nonce);
        aes.Encrypt(nonce, plaintext, destination[..plaintext.Length], destination.Slice(plaintext.Length, TagLength), additional);
    }

    /// <summary>Decrypts into <paramref name="destination"/>, which is <see cref="TagLength"/> bytes shorter than <paramref name="encrypted"/>.</summary>
    public void Open(ReadOnlySpan<byte> encrypted, Span<byte> destination, ReadOnlySpan<byte> additional = default)
    {
        if (encrypted.Length < TagLength)
        {
            throw new ProtocolException(ProtocolError.DecryptionFailed);
        }
        Span<byte> nonce = stackalloc byte[12];
        NextNonce(nonce);
        try
        {
            aes.Decrypt(nonce, encrypted[..^TagLength], encrypted[^TagLength..], destination, additional);
        }
        catch (CryptographicException)
        {
            throw new ProtocolException(ProtocolError.DecryptionFailed);
        }
    }

    private void NextNonce(Span<byte> nonce)
    {
        nonce.Clear();
        BinaryPrimitives.WriteUInt64BigEndian(nonce[4..], count);
        // The framework reserves the last nonce.
        count = count < ulong.MaxValue ? count + 1 : throw new ProtocolException(ProtocolError.DecryptionFailed);
    }

    public void Dispose() => aes.Dispose();
}

/// <summary>
/// The Noise_XXhfs_P256+MLKEM768_AESGCM_SHA256 handshake of the Noise Protocol Framework,
/// revision 34, with its extension for hybrid forward secrecy.
/// </summary>
/// <remarks>
/// The side that connected writes the first and third messages and the side that listened writes
/// the second. Afterwards both sides share keys that nobody else has, and each knows that the
/// other holds the secret key for <see cref="RemoteIdentity"/>.
/// </remarks>
internal sealed class NoiseHandshake : IDisposable
{
    private readonly bool isInitiator;
    private readonly DeviceIdentity identity;
    private readonly byte[] ephemeral;
    /// <summary>The initiator's ML-KEM key.</summary>
    private readonly MLKem768Key? kemKey;
    private readonly Func<byte[], (byte[] Ciphertext, byte[] SharedSecret)> encapsulate;
    private byte[]? remoteKemKey;
    private byte[]? remoteEphemeral;
    private byte[] hash;
    private byte[] chainingKey;
    /// <summary>Encrypts with the newest key, or <see langword="null"/> before there is one.</summary>
    private NoiseCipher? cipher;

    /// <summary>Starts a handshake. Tests pass the last three values, which are otherwise random.</summary>
    public NoiseHandshake(
        bool isInitiator,
        DeviceIdentity identity,
        ReadOnlySpan<byte> prologue,
        byte[]? ephemeral = null,
        byte[]? kemSeed = null,
        Func<byte[], (byte[] Ciphertext, byte[] SharedSecret)>? encapsulate = null)
    {
        this.isInitiator = isInitiator;
        this.identity = identity;
        this.ephemeral = ephemeral ?? P256.NewPrivateKey();
        kemKey = isInitiator ? new MLKem768Key(kemSeed) : null;
        this.encapsulate = encapsulate ?? MLKem768Key.Encapsulate;
        hash = SHA256.HashData("Noise_XXhfs_P256+MLKEM768_AESGCM_SHA256"u8);
        chainingKey = hash;
        MixHash(prologue);
    }

    /// <summary>The other side's public identity, once its message has been read.</summary>
    public PublicIdentity? RemoteIdentity { get; private set; }

    /// <summary>
    /// The hash of the whole handshake. Once it is finished, both sides have the same value, and
    /// it is different for every connection.
    /// </summary>
    public byte[] Binding => hash;

    /// <summary><c>-&gt; e, e1</c></summary>
    public byte[] WriteFirst() => [.. WriteEphemeral(), .. EncryptAndHash(kemKey!.PublicKey), .. EncryptAndHash([])];

    public void ReadFirst(ReadOnlySpan<byte> message)
    {
        ReadEphemeral(ref message);
        remoteKemKey = DecryptAndHash(Take(MLKem768Key.PublicKeyLength, ref message));
        DecryptAndHash(message);
    }

    /// <summary><c>&lt;- e, ee, ekem1, s, es</c></summary>
    public byte[] WriteSecond(ReadOnlySpan<byte> payload)
    {
        var first = WriteEphemeral();
        MixKey(ephemeral, remoteEphemeral);
        var (ciphertext, secret) = CheckingKeys(() => encapsulate(remoteKemKey!));
        var second = EncryptAndHash(ciphertext);
        MixKey(secret);
        var third = EncryptAndHash(identity.PublicIdentity.RawRepresentation.Span);
        MixKey(identity.Secret, remoteEphemeral);
        return [.. first, .. second, .. third, .. EncryptAndHash(payload)];
    }

    public byte[] ReadSecond(ReadOnlySpan<byte> message)
    {
        ReadEphemeral(ref message);
        MixKey(ephemeral, remoteEphemeral);
        var ciphertext = DecryptAndHash(Take(MLKem768Key.CiphertextLength + NoiseCipher.TagLength, ref message));
        MixKey(CheckingKeys(() => kemKey!.Decapsulate(ciphertext)));
        ReadIdentity(ref message);
        MixKey(ephemeral, RemoteIdentity!.RawRepresentation.Span);
        return DecryptAndHash(message);
    }

    /// <summary><c>-&gt; s, se</c></summary>
    public byte[] WriteThird(ReadOnlySpan<byte> payload)
    {
        var first = EncryptAndHash(identity.PublicIdentity.RawRepresentation.Span);
        MixKey(identity.Secret, remoteEphemeral);
        return [.. first, .. EncryptAndHash(payload)];
    }

    public byte[] ReadThird(ReadOnlySpan<byte> message)
    {
        ReadIdentity(ref message);
        MixKey(ephemeral, RemoteIdentity!.RawRepresentation.Span);
        return DecryptAndHash(message);
    }

    /// <summary>The keys for the records that follow the third message.</summary>
    public (byte[] Sending, byte[] Receiving) Finish()
    {
        var (first, second) = Expand([]);
        return isInitiator ? (first, second) : (second, first);
    }

    private byte[] WriteEphemeral()
    {
        var publicKey = ephemeral[..P256.PublicKeyLength];
        MixHash(publicKey);
        return publicKey;
    }

    private void ReadEphemeral(ref ReadOnlySpan<byte> message)
    {
        remoteEphemeral = Take(P256.PublicKeyLength, ref message).ToArray();
        MixHash(remoteEphemeral);
    }

    private void ReadIdentity(ref ReadOnlySpan<byte> message)
    {
        var publicKey = DecryptAndHash(Take(P256.PublicKeyLength + NoiseCipher.TagLength, ref message));
        try
        {
            RemoteIdentity = PublicIdentity.FromRawRepresentation(publicKey);
        }
        catch (CryptographicException)
        {
            throw new ProtocolException(ProtocolError.MalformedFrame);
        }
    }

    private static ReadOnlySpan<byte> Take(int length, ref ReadOnlySpan<byte> message)
    {
        if (message.Length < length)
        {
            throw new ProtocolException(ProtocolError.MalformedFrame);
        }
        var part = message[..length];
        message = message[length..];
        return part;
    }

    private void MixHash(ReadOnlySpan<byte> data) => hash = SHA256.HashData([.. hash, .. data]);

    private void MixKey(ReadOnlySpan<byte> privateKey, ReadOnlySpan<byte> publicKey)
    {
        byte[] secret;
        try
        {
            secret = P256.SharedSecret(privateKey, publicKey);
        }
        catch (CryptographicException)
        {
            throw new ProtocolException(ProtocolError.MalformedFrame);
        }
        MixKey(secret);
    }

    /// <summary>Reports a key or ciphertext that the other side got wrong as a protocol error.</summary>
    private static T CheckingKeys<T>(Func<T> operation)
    {
        try
        {
            return operation();
        }
        catch (CryptographicException)
        {
            throw new ProtocolException(ProtocolError.MalformedFrame);
        }
    }

    private void MixKey(ReadOnlySpan<byte> secret)
    {
        (chainingKey, var key) = Expand(secret);
        cipher?.Dispose();
        cipher = new NoiseCipher(key);
    }

    /// <summary>The framework's HKDF with two outputs.</summary>
    private (byte[] First, byte[] Second) Expand(ReadOnlySpan<byte> secret)
    {
        var temporary = P256.Hmac(chainingKey, secret);
        var first = P256.Hmac(temporary, [1]);
        return (first, P256.Hmac(temporary, [.. first, 2]));
    }

    private byte[] EncryptAndHash(ReadOnlySpan<byte> plaintext)
    {
        var encrypted = plaintext.ToArray();
        if (cipher is not null)
        {
            encrypted = new byte[plaintext.Length + NoiseCipher.TagLength];
            cipher.Seal(plaintext, encrypted, hash);
        }
        MixHash(encrypted);
        return encrypted;
    }

    private byte[] DecryptAndHash(ReadOnlySpan<byte> encrypted)
    {
        var plaintext = encrypted.ToArray();
        if (cipher is not null)
        {
            plaintext = new byte[Math.Max(0, encrypted.Length - NoiseCipher.TagLength)];
            cipher.Open(encrypted, plaintext, hash);
        }
        MixHash(encrypted);
        return plaintext;
    }

    public void Dispose()
    {
        cipher?.Dispose();
        kemKey?.Dispose();
    }
}
