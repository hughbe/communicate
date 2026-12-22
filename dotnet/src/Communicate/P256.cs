using System.Globalization;
using System.Numerics;
using System.Security.Cryptography;

namespace Communicate;

/// <summary>The P-256 operations that the handshake and the code exchange need.</summary>
/// <remarks>
/// Public keys are in X9.63 form: the byte 4, then the x and y coordinates. Private keys are the
/// public key followed by the secret number. .NET's own cryptography does every calculation that
/// involves a private key.
/// </remarks>
internal static class P256
{
    public const int CoordinateLength = 32;
    public const int PublicKeyLength = 1 + (2 * CoordinateLength);
    public const int PrivateKeyLength = PublicKeyLength + CoordinateLength;

    private static readonly BigInteger Prime = Parse("0FFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF");
    private static readonly BigInteger B = Parse("05AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B");

    private static BigInteger Parse(string hex) => BigInteger.Parse(hex, NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture);

    public static byte[] NewPrivateKey()
    {
        using var key = ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);
        var parameters = key.ExportParameters(includePrivateParameters: true);
        return [4, .. parameters.Q.X!, .. parameters.Q.Y!, .. parameters.D!];
    }

    /// <summary>Throws unless <paramref name="publicKey"/> is a point on the curve.</summary>
    public static void CheckPublicKey(ReadOnlySpan<byte> publicKey)
    {
        if (publicKey.Length == PublicKeyLength && publicKey[0] == 4)
        {
            var x = Read(publicKey.Slice(1, CoordinateLength));
            var y = Read(publicKey[(1 + CoordinateLength)..]);
            if (x < Prime && y < Prime && y * y % Prime == RightHandSide(x))
            {
                return;
            }
        }
        throw new CryptographicException("The key is not a point on the P-256 curve.");
    }

    /// <summary>The x-coordinate of <paramref name="publicKey"/> multiplied by the secret number of <paramref name="privateKey"/>.</summary>
    public static byte[] SharedSecret(ReadOnlySpan<byte> privateKey, ReadOnlySpan<byte> publicKey)
    {
        CheckPublicKey(publicKey);
        using var key = ECDiffieHellman.Create(Parameters(privateKey[..PublicKeyLength], privateKey[PublicKeyLength..].ToArray()));
        using var other = ECDiffieHellman.Create(Parameters(publicKey, null));
        return key.DeriveRawSecretAgreement(other.PublicKey);
    }

    /// <summary>
    /// The point with the given x-coordinate and an even y-coordinate, or <see langword="null"/>
    /// if the curve has none.
    /// </summary>
    public static byte[]? PointFromX(ReadOnlySpan<byte> coordinate)
    {
        var x = Read(coordinate);
        if (coordinate.Length != CoordinateLength || x >= Prime)
        {
            return null;
        }
        var square = RightHandSide(x);
        var y = BigInteger.ModPow(square, (Prime + 1) / 4, Prime);
        if (y * y % Prime != square)
        {
            return null;
        }
        if (!y.IsEven)
        {
            y = Prime - y;
        }
        var point = new byte[PublicKeyLength];
        point[0] = 4;
        coordinate.CopyTo(point.AsSpan(1));
        var written = y.ToByteArray(isUnsigned: true, isBigEndian: true);
        written.CopyTo(point, PublicKeyLength - written.Length);
        return point;
    }

    /// <summary>HMAC-SHA256.</summary>
    public static byte[] Hmac(ReadOnlySpan<byte> key, ReadOnlySpan<byte> data) => HMACSHA256.HashData(key, data);

    private static BigInteger Read(ReadOnlySpan<byte> bytes) => new(bytes, isUnsigned: true, isBigEndian: true);

    /// <summary>x³ - 3x + b, which is y² for every point on the curve.</summary>
    private static BigInteger RightHandSide(BigInteger x) => ((((x * x) + Prime - 3) * x) + B) % Prime;

    private static ECParameters Parameters(ReadOnlySpan<byte> publicKey, byte[]? secret) => new()
    {
        Curve = ECCurve.NamedCurves.nistP256,
        Q = new ECPoint
        {
            X = publicKey.Slice(1, CoordinateLength).ToArray(),
            Y = publicKey[(1 + CoordinateLength)..].ToArray(),
        },
        D = secret,
    };
}
