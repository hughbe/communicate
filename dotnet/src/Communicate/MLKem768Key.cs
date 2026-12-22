using System.Security.Cryptography;
using Org.BouncyCastle.Crypto.Kems;
using Org.BouncyCastle.Crypto.Parameters;

namespace Communicate;

/// <summary>
/// An ML-KEM-768 key, which protects connections from someone who records them now and has a
/// quantum computer later.
/// </summary>
/// <remarks>
/// Uses .NET's own implementation where the operating system has one, which is recent versions of
/// Windows and Linux. Everywhere else it uses BouncyCastle's. Both give the same results.
/// </remarks>
internal sealed class MLKem768Key : IDisposable
{
    public const int PublicKeyLength = 1184;
    public const int CiphertextLength = 1088;
    public const int SharedSecretLength = 32;
    public const int SeedLength = 64;

    private readonly MLKem? systemKey;
    private readonly MLKemPrivateKeyParameters? managedKey;

    /// <summary>Creates a key from a seed, or a random one.</summary>
    /// <param name="seed">The key's 64-byte seed.</param>
    /// <param name="useSystem">Whether to use .NET's implementation. Tests choose one to compare them.</param>
    public MLKem768Key(byte[]? seed = null, bool? useSystem = null)
    {
        seed ??= RandomNumberGenerator.GetBytes(SeedLength);
        if (useSystem ?? MLKem.IsSupported)
        {
            systemKey = MLKem.ImportPrivateSeed(MLKemAlgorithm.MLKem768, seed);
            PublicKey = systemKey.ExportEncapsulationKey();
        }
        else
        {
            managedKey = MLKemPrivateKeyParameters.FromSeed(MLKemParameters.ml_kem_768, seed);
            PublicKey = managedKey.GetPublicKeyEncoded();
        }
    }

    /// <summary>The half of the key that the other side gets.</summary>
    public byte[] PublicKey { get; }

    /// <summary>Makes a random secret and encrypts it so that only the owner of <paramref name="publicKey"/> can read it.</summary>
    /// <exception cref="CryptographicException"><paramref name="publicKey"/> is not a valid key.</exception>
    public static (byte[] Ciphertext, byte[] SharedSecret) Encapsulate(byte[] publicKey) => Encapsulate(publicKey, MLKem.IsSupported);

    public static (byte[] Ciphertext, byte[] SharedSecret) Encapsulate(byte[] publicKey, bool useSystem)
    {
        var ciphertext = new byte[CiphertextLength];
        var secret = new byte[SharedSecretLength];
        try
        {
            if (useSystem)
            {
                using var key = MLKem.ImportEncapsulationKey(MLKemAlgorithm.MLKem768, publicKey);
                key.Encapsulate(ciphertext, secret);
            }
            else
            {
                var encapsulator = new MLKemEncapsulator(MLKemParameters.ml_kem_768);
                encapsulator.Init(MLKemPublicKeyParameters.FromEncoding(MLKemParameters.ml_kem_768, publicKey));
                encapsulator.Encapsulate(ciphertext, secret);
            }
        }
        catch (ArgumentException exception)
        {
            throw new CryptographicException("The ML-KEM key is not valid.", exception);
        }
        return (ciphertext, secret);
    }

    /// <summary>Reads the secret in a ciphertext made for this key. A ciphertext that was changed gives an unrelated secret.</summary>
    /// <exception cref="CryptographicException"><paramref name="ciphertext"/> has the wrong length.</exception>
    public byte[] Decapsulate(byte[] ciphertext)
    {
        if (ciphertext.Length != CiphertextLength)
        {
            throw new CryptographicException("The ML-KEM ciphertext has the wrong length.");
        }
        if (systemKey is not null)
        {
            return systemKey.Decapsulate(ciphertext);
        }
        var secret = new byte[SharedSecretLength];
        var decapsulator = new MLKemDecapsulator(MLKemParameters.ml_kem_768);
        decapsulator.Init(managedKey!);
        decapsulator.Decapsulate(ciphertext, secret);
        return secret;
    }

    public void Dispose() => systemKey?.Dispose();
}
