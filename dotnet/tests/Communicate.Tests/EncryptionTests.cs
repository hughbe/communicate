using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using static Communicate.Tests.TestSupport;

namespace Communicate.Tests;

/// <summary>The values that <c>scripts/make-test-vectors.py</c> calculates.</summary>
internal sealed record EncryptionVectors(EncryptionVectors.HandshakeValues Handshake, EncryptionVectors.SessionValues Session, EncryptionVectors.CodeValues[] Codes)
{
    private static readonly JsonSerializerOptions Options = new(JsonSerializerDefaults.Web);

    public sealed record KemValues(string Seed, string PublicKey, string Ciphertext, string SharedSecret);

    public sealed record HandshakeValues(
        KemValues Kem,
        string InitiatorIdentity, string InitiatorEphemeral, string ResponderIdentity, string ResponderEphemeral,
        string InitiatorPayload, string ResponderPayload, string[] Messages, string Binding, string InitiatorSendKey, string InitiatorReceiveKey);

    public sealed record SessionValues(string InitiatorStream, string ResponderStream, string[] Records);

    public sealed record CodeValues(
        string Code, string Generator, string EnteringScalar, string ShowingScalar,
        string EnteringShare, string ShowingShare, string EnteringProof, string ShowingProof);

    public static EncryptionVectors Load() => JsonSerializer.Deserialize<EncryptionVectors>(
        File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory, "testdata", "encryption.json")), Options)!;
}

public class EncryptionTests
{
    private static readonly byte[] Binding = SHA256.HashData("connection"u8);

    private static byte[] Hex(string value) => Convert.FromHexString(value);

    [Fact]
    public void The_handshake_agrees_with_a_separate_implementation()
    {
        var vector = EncryptionVectors.Load().Handshake;
        using var initiator = new NoiseHandshake(true, DeviceIdentity.FromSecretRepresentation(Hex(vector.InitiatorIdentity)), WireProtocol.Prologue, Hex(vector.InitiatorEphemeral), Hex(vector.Kem.Seed));
        using var responder = new NoiseHandshake(false, DeviceIdentity.FromSecretRepresentation(Hex(vector.ResponderIdentity)), WireProtocol.Prologue, Hex(vector.ResponderEphemeral), encapsulate: _ => (Hex(vector.Kem.Ciphertext), Hex(vector.Kem.SharedSecret)));
        var messages = vector.Messages.Select(Hex).ToArray();

        Assert.Equal(messages[0], initiator.WriteFirst());
        responder.ReadFirst(messages[0]);
        Assert.Equal(messages[1], responder.WriteSecond(Hex(vector.ResponderPayload)));
        Assert.Equal(Hex(vector.ResponderPayload), initiator.ReadSecond(messages[1]));
        Assert.Equal(messages[2], initiator.WriteThird(Hex(vector.InitiatorPayload)));
        Assert.Equal(Hex(vector.InitiatorPayload), responder.ReadThird(messages[2]));
        Assert.Equal(Hex(vector.Binding), initiator.Binding);
        Assert.Equal(Hex(vector.Binding), responder.Binding);
        Assert.Equal(Hex(vector.InitiatorSendKey), initiator.Finish().Sending);
        Assert.Equal(Hex(vector.InitiatorSendKey), responder.Finish().Receiving);
        Assert.Equal(Hex(vector.InitiatorReceiveKey), initiator.Finish().Receiving);
        Assert.Equal(Hex(vector.InitiatorReceiveKey), responder.Finish().Sending);
    }

    /// <summary>BouncyCastle's ML-KEM, and .NET's where this computer has it.</summary>
    public static IEnumerable<object[]> KemImplementations() => MLKem.IsSupported ? [[false], [true]] : [[false]];

    [Theory]
    [MemberData(nameof(KemImplementations))]
    public void ML_KEM_agrees_with_a_separate_implementation(bool useSystem)
    {
        var vector = EncryptionVectors.Load().Handshake.Kem;
        using var key = new MLKem768Key(Hex(vector.Seed), useSystem);
        Assert.Equal(Hex(vector.PublicKey), key.PublicKey);
        Assert.Equal(Hex(vector.SharedSecret), key.Decapsulate(Hex(vector.Ciphertext)));

        var (ciphertext, secret) = MLKem768Key.Encapsulate(key.PublicKey, useSystem);
        Assert.Equal(secret, key.Decapsulate(ciphertext));
        ciphertext[0] ^= 1;
        Assert.NotEqual(secret, key.Decapsulate(ciphertext));

        // Numbers that are too large, and keys of the wrong length.
        // Linux reports some of these with a type derived from CryptographicException.
        byte[] tooLarge = [0xFF, 0xFF, 0xFF, .. key.PublicKey[3..]];
        Assert.ThrowsAny<CryptographicException>(() => MLKem768Key.Encapsulate(tooLarge, useSystem));
        Assert.ThrowsAny<CryptographicException>(() => MLKem768Key.Encapsulate(key.PublicKey[1..], useSystem));
        Assert.ThrowsAny<CryptographicException>(() => key.Decapsulate(ciphertext[1..]));
    }

    [Fact]
    public void The_ML_KEM_secret_protects_the_connection_too()
    {
        // Both sides have the same elliptic curve secrets but different ML-KEM secrets.
        using var initiator = new NoiseHandshake(true, new DeviceIdentity(), WireProtocol.Prologue);
        using var responder = new NoiseHandshake(
            false, new DeviceIdentity(), WireProtocol.Prologue, encapsulate: key => (MLKem768Key.Encapsulate(key).Ciphertext, new byte[32]));
        responder.ReadFirst(initiator.WriteFirst());
        var second = responder.WriteSecond([]);
        Assert.Equal(ProtocolError.DecryptionFailed, Assert.Throws<ProtocolException>(() => initiator.ReadSecond(second)).Error);
    }

    [Fact]
    public void Changing_any_byte_of_a_handshake_message_makes_the_handshake_fail()
    {
        foreach (var changed in Enumerable.Range(0, 3))
        {
            foreach (var position in new[] { 0, 1, 40, 64, 70, 108, 150, 173, 600, 1168, 1185, 1248 })
            {
                using var initiator = new NoiseHandshake(true, new DeviceIdentity(), WireProtocol.Prologue);
                using var responder = new NoiseHandshake(false, new DeviceIdentity(), WireProtocol.Prologue);
                byte[] Pass(byte[] message, int number)
                {
                    if (number == changed)
                    {
                        message[position % message.Length] ^= 1;
                    }
                    return message;
                }
                Assert.Throws<ProtocolException>(() =>
                {
                    responder.ReadFirst(Pass(initiator.WriteFirst(), 0));
                    initiator.ReadSecond(Pass(responder.WriteSecond(new byte[13]), 1));
                    responder.ReadThird(Pass(initiator.WriteThird(new byte[13]), 2));
                });
            }
        }
    }

    [Fact]
    public void Records_that_are_changed_repeated_or_reordered_are_refused()
    {
        var key = RandomNumberGenerator.GetBytes(32);
        using var sender = new NoiseCipher(key);
        var records = Enumerable.Range(0, 3).Select(index =>
        {
            var sealedBytes = new byte[5 + NoiseCipher.TagLength];
            sender.Seal([1, 2, 3, 4, (byte)index], sealedBytes);
            return sealedBytes;
        }).ToArray();

        void Read(params byte[][] values)
        {
            using var receiver = new NoiseCipher(key);
            foreach (var value in values)
            {
                receiver.Open(value, new byte[Math.Max(0, value.Length - NoiseCipher.TagLength)]);
            }
        }
        Read(records);
        byte[] changed = [.. records[0][..^1], (byte)(records[0][^1] ^ 1)];
        foreach (var broken in new byte[][][] { [records[0], records[0]], [records[0], records[2]], [records[1]], [changed], [new byte[15]], [[]] })
        {
            Assert.Equal(ProtocolError.DecryptionFailed, Assert.Throws<ProtocolException>(() => Read(broken)).Error);
        }
    }

    [Fact]
    public void The_code_exchange_agrees_with_a_separate_implementation()
    {
        var vectors = EncryptionVectors.Load();
        var binding = Hex(vectors.Handshake.Binding);
        foreach (var vector in vectors.Codes)
        {
            Assert.Equal(Hex(vector.Generator), CodeExchange.Generator(vector.Code, binding)[1..33]);
            var types = new CodeExchange(vector.Code, CodeExchangeRole.TypesCode, binding, Hex(vector.EnteringScalar));
            var shows = new CodeExchange(vector.Code, CodeExchangeRole.ShowsCode, binding, Hex(vector.ShowingScalar));
            Assert.Equal(Hex(vector.EnteringShare), types.Share.ToArray());
            Assert.Equal(Hex(vector.ShowingShare), shows.Share.ToArray());
            Assert.Equal(Hex(vector.EnteringProof), types.CreateProof(shows.Share.Span).Value.ToArray());
            Assert.Equal(Hex(vector.ShowingProof), shows.CreateProof(types.Share.Span).Value.ToArray());
        }
    }

    [Theory]
    [InlineData("123456", "connection", true)]
    [InlineData("123457", "connection", false)]
    [InlineData("123456", "another connection", false)]
    public void Only_the_same_code_on_the_same_connection_is_accepted(string typed, string connection, bool accepted)
    {
        var types = new CodeExchange(typed, CodeExchangeRole.TypesCode, SHA256.HashData(Encoding.UTF8.GetBytes(connection)));
        var shows = new CodeExchange("123456", CodeExchangeRole.ShowsCode, Binding);
        var (first, second) = (types.CreateProof(shows.Share.Span), shows.CreateProof(types.Share.Span));
        Assert.Equal(accepted, second.Matches(first.Value.Span));
        Assert.Equal(accepted, first.Matches(second.Value.Span));

        // Sending a device's own values back to it proves nothing.
        var reflected = shows.CreateProof(shows.Share.Span);
        Assert.False(reflected.Matches(reflected.Value.Span));
    }

    [Fact]
    public void Keys_that_are_not_points_on_the_curve_are_refused()
    {
        var exchange = new CodeExchange("123456", CodeExchangeRole.ShowsCode, Binding);
        foreach (var share in new byte[][] { [], new byte[31], new byte[33], Enumerable.Repeat((byte)0xFF, 32).ToArray() })
        {
            Assert.Equal(ProtocolError.MalformedFrame, Assert.Throws<ProtocolException>(() => exchange.CreateProof(share)).Error);
        }
        var identity = new DeviceIdentity();
        var key = identity.PublicIdentity.RawRepresentation.ToArray();
        Assert.Equal(identity.PublicIdentity, PublicIdentity.FromRawRepresentation(key));
        key[^1] ^= 1;
        Assert.Throws<CryptographicException>(() => PublicIdentity.FromRawRepresentation(key));
        Assert.Throws<CryptographicException>(() => PublicIdentity.FromRawRepresentation(new byte[65]));
        Assert.Throws<CryptographicException>(() => PublicIdentity.FromRawRepresentation(key.AsSpan(0, 64)));
        Assert.Throws<CryptographicException>(() => DeviceIdentity.FromSecretRepresentation(new byte[97]));
    }

    [Fact]
    public async Task Both_sides_learn_the_right_identity_and_a_code_works_across_a_connection()
    {
        var (phone, computer) = (new DeviceIdentity(), new DeviceIdentity());
        var (client, server) = await ConnectPairAsync(phone, computer);
        Assert.Equal(new RemoteDevice("Server", computer.PublicIdentity), client.Device);
        Assert.Equal(new RemoteDevice("Client", phone.PublicIdentity), server.Device);
        Assert.Equal(phone.PublicIdentity, DeviceIdentity.FromSecretRepresentation(phone.SecretRepresentation).PublicIdentity);

        var types = client.CreateCodeExchange("483920", CodeExchangeRole.TypesCode);
        var shows = server.CreateCodeExchange("483920", CodeExchangeRole.ShowsCode);
        Assert.True(shows.CreateProof(types.Share.Span).Matches(types.CreateProof(shows.Share.Span).Value.Span));

        // The same code on another connection, as when a device in the middle passes values on.
        var (otherClient, otherServer) = await ConnectPairAsync(phone, computer);
        var other = otherServer.CreateCodeExchange("483920", CodeExchangeRole.ShowsCode);
        Assert.False(other.CreateProof(types.Share.Span).Matches(types.CreateProof(other.Share.Span).Value.Span));
        foreach (var connection in new[] { client, server, otherClient, otherServer })
        {
            await connection.DisposeAsync();
        }
    }

    [Fact]
    public async Task Someone_watching_the_network_sees_neither_messages_nor_names()
    {
        var seen = new ConcurrentQueue<byte[]>();
        var (port, stop, _) = await StartServerAsync(EchoAsync, "Secret server");
        var proxy = StartProxy(port, bytes =>
        {
            seen.Enqueue(bytes);
            return bytes;
        });
        await using var connection = await Connection.ConnectAsync("127.0.0.1", proxy, "Secret phone");
        await connection.SendAsync(Message.FromText("hunter2"));
        Assert.Equal("hunter2", (await connection.ReceiveAsync())?.Text);
        var bytes = Encoding.Latin1.GetString(seen.SelectMany(part => part).ToArray());
        Assert.Contains("communicate", bytes, StringComparison.Ordinal);
        Assert.DoesNotContain("hunter2", bytes, StringComparison.Ordinal);
        Assert.DoesNotContain("Secret", bytes, StringComparison.Ordinal);
        Assert.DoesNotContain("public.utf8", bytes, StringComparison.Ordinal);
        await stop.CancelAsync();
    }

    [Fact]
    public async Task A_message_that_was_changed_on_the_way_is_refused()
    {
        var failure = new TaskCompletionSource<Exception?>();
        var (port, stop, _) = await StartServerAsync(async (connection, token) =>
            failure.SetResult(await Record.ExceptionAsync(() => connection.ReceiveAsync(cancellationToken: token))));
        var changing = false;
        var proxy = StartProxy(port, bytes =>
        {
            if (Volatile.Read(ref changing))
            {
                bytes[^1] ^= 1;
            }
            return bytes;
        });
        await using var connection = await Connection.ConnectAsync("127.0.0.1", proxy);
        await Task.Delay(300);
        Volatile.Write(ref changing, true);
        await connection.SendAsync(Message.FromText("Pay 10"));
        var exception = Assert.IsType<ProtocolException>(await failure.Task.WaitAsync(TimeSpan.FromSeconds(10)));
        Assert.Equal(ProtocolError.DecryptionFailed, exception.Error);
        await stop.CancelAsync();
    }

    [Fact]
    public async Task A_device_that_never_answers_does_not_keep_a_connection_waiting()
    {
        using var stop = new CancellationTokenSource();
        var (port, _) = StartRawServer(_ => Task.Delay(Timeout.Infinite, stop.Token));
        var error = await Assert.ThrowsAsync<ProtocolException>(
            () => Connection.ConnectAsync("127.0.0.1", port).WaitAsync(TimeSpan.FromSeconds(20)));
        Assert.Equal(ProtocolError.HandshakeTimedOut, error.Error);
        await stop.CancelAsync();
    }
}
