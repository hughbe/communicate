using System.Buffers;
using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;
using System.Runtime.CompilerServices;
using System.Text.Json;

namespace Communicate;

/// <summary>
/// A connection to another communicator that sends and receives <see cref="Message"/> values.
/// </summary>
/// <remarks>
/// <para>
/// Everything sent on a connection is encrypted, and each side has proved its
/// <see cref="PublicIdentity"/> to the other by the time you get it. Encryption doesn't tell you
/// whose device you reached, so pair the devices before you send anything private. The device that
/// connected calls <see cref="PairAsync"/>, and the other calls <see cref="PairingHost.AdmitAsync"/>.
/// </para>
/// <para>
/// When this side has nothing more to send, call <see cref="CloseAsync(CancellationToken)"/>, keep
/// receiving until <see cref="ReceiveAsync(IProgress{Transfer}?, CancellationToken)"/> returns
/// <see langword="null"/>, then call <see cref="FinishAsync(TimeSpan?, CancellationToken)"/>
/// and dispose the connection. A <see cref="Communicator.HostAsync"/> handler only needs to
/// return: the communicator finishes the connection for you.
/// </para>
/// <para>
/// Several threads can send at once. Only one may receive at a time.
/// </para>
/// <code>
/// await using var connection = await communicator.ConnectAsync("192.168.1.20", 49152);
/// await connection.SendAsync(Message.FromText("Hello"));
/// await connection.CloseAsync();
/// await foreach (var message in connection.ReceiveAllAsync())
/// {
///     Console.WriteLine(message.Text ?? message.ToString());
/// }
/// await connection.FinishAsync();
/// </code>
/// </remarks>
public sealed partial class Connection : IAsyncDisposable
{
    private readonly Socket socket;
    private readonly NetworkStream stream;
    private readonly BufferedStream reader;
    private readonly SemaphoreSlim writeLock = new(1, 1);
    private readonly SemaphoreSlim readLock = new(1, 1);
    private readonly MessageAssembler assembler;
    private readonly byte[] record = new byte[2 + ushort.MaxValue];
    /// <summary>Decrypted bytes that haven't been read as frames yet are between the two offsets.</summary>
    private byte[] decrypted = new byte[WireProtocol.ChunkSize + ushort.MaxValue];
    private int decryptedStart;
    private int decryptedEnd;
    private NoiseCipher? sending;
    private NoiseCipher? receiving;
    private byte[] binding = [];
    private readonly object closingLock = new();
    private int lastMessageId;
    private bool sentGoodbye;
    private bool receivedGoodbye;
    private bool sentEndOfStream;
    /// <summary>Whether the other side sent a pairing frame when this side expected messages.</summary>
    private volatile bool receivedUnexpectedPairing;

    private Connection(Socket socket, string localName, long maximumMessageSize)
    {
        socket.NoDelay = true;
        // Notices within about 25 seconds when the other device has left the network without
        // closing the connection, which would otherwise look like silence.
        socket.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.KeepAlive, true);
        socket.SetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveTime, 10);
        socket.SetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveInterval, 5);
        socket.SetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveRetryCount, 3);
        assembler = new MessageAssembler { MaximumContentLength = maximumMessageSize };
        this.socket = socket;
        stream = new NetworkStream(socket, ownsSocket: true);
        // For reading only. Writes go straight to the socket.
        reader = new BufferedStream(stream, 128 * 1024);
        LocalName = localName;
        RemoteEndPoint = socket.RemoteEndPoint;
    }

    private string LocalName { get; }

    /// <summary>The address of the other side.</summary>
    public EndPoint? RemoteEndPoint { get; }

    /// <summary>The device at the other end.</summary>
    public RemoteDevice Device { get; private set; } = null!;

    /// <summary>Connects to a host name or IP address and port.</summary>
    /// <param name="host">The other device's host name or IP address.</param>
    /// <param name="port">The port the other device listens on.</param>
    /// <param name="localName">The name the other side sees for this device. Defaults to the computer name.</param>
    /// <param name="identity">The key that proves who this device is. The default is a new one, which the other side can't recognize next time.</param>
    /// <param name="maximumMessageSize">The largest message content this side accepts, in bytes.</param>
    /// <param name="cancellationToken">Cancels connecting.</param>
    internal static async Task<Connection> ConnectAsync(
        string host,
        int port,
        string? localName = null,
        DeviceIdentity? identity = null,
        long maximumMessageSize = Communicator.DefaultMaximumMessageSize,
        CancellationToken cancellationToken = default)
    {
        localName ??= Communicator.DefaultName;
        identity ??= new DeviceIdentity();
        var socket = new Socket(SocketType.Stream, ProtocolType.Tcp);
        try
        {
            await socket.ConnectAsync(host, port, cancellationToken).ReportCancellationAsync(cancellationToken).ConfigureAwait(false);
            var connection = await OpenAsync(socket, isInitiator: true, localName, identity, maximumMessageSize, cancellationToken).ConfigureAwait(false);
            connection.redial = token => ConnectAsync(host, port, localName, identity, maximumMessageSize, token);
            return connection;
        }
        catch
        {
            socket.Dispose();
            throw;
        }
    }

    /// <summary>Connects to the first of <paramref name="addresses"/> that accepts the connection.</summary>
    /// <param name="addresses">The other device's IP addresses.</param>
    /// <param name="port">The port the other device listens on.</param>
    /// <param name="localName">The name the other side sees for this device. Defaults to the computer name.</param>
    /// <param name="identity">The key that proves who this device is. The default is a new one, which the other side can't recognize next time.</param>
    /// <param name="maximumMessageSize">The largest message content this side accepts, in bytes.</param>
    /// <param name="cancellationToken">Cancels connecting.</param>
    internal static async Task<Connection> ConnectAsync(
        IReadOnlyList<IPAddress> addresses,
        int port,
        string? localName = null,
        DeviceIdentity? identity = null,
        long maximumMessageSize = Communicator.DefaultMaximumMessageSize,
        CancellationToken cancellationToken = default)
    {
        localName ??= Communicator.DefaultName;
        identity ??= new DeviceIdentity();
        var socket = new Socket(SocketType.Stream, ProtocolType.Tcp);
        try
        {
            await socket.ConnectAsync(addresses.ToArray(), port, cancellationToken).ReportCancellationAsync(cancellationToken).ConfigureAwait(false);
            var connection = await OpenAsync(socket, isInitiator: true, localName, identity, maximumMessageSize, cancellationToken).ConfigureAwait(false);
            connection.redial = token => ConnectAsync(addresses, port, localName, identity, maximumMessageSize, token);
            return connection;
        }
        catch
        {
            socket.Dispose();
            throw;
        }
    }

    /// <summary>Wraps a connected socket and runs the handshake.</summary>
    internal static async Task<Connection> OpenAsync(
        Socket socket,
        bool isInitiator,
        string localName,
        DeviceIdentity identity,
        long maximumMessageSize,
        CancellationToken cancellationToken,
        byte[]? ephemeral = null,
        byte[]? kemSeed = null)
    {
        var connection = new Connection(socket, localName, maximumMessageSize);
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeout.CancelAfter(WireProtocol.HandshakeTimeout);
        using var handshake = new NoiseHandshake(isInitiator, identity, WireProtocol.Prologue, ephemeral, kemSeed);
        try
        {
            await connection.ShakeHandsAsync(handshake, isInitiator, timeout.Token).ConfigureAwait(false);
            return connection;
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            await connection.DisposeAsync().ConfigureAwait(false);
            throw new ProtocolException(ProtocolError.HandshakeTimedOut);
        }
        catch
        {
            await connection.DisposeAsync().ConfigureAwait(false);
            throw;
        }
    }

    /// <summary>Exchanges hellos, runs the handshake and sets up the keys for the rest of the connection.</summary>
    private async Task ShakeHandsAsync(NoiseHandshake handshake, bool isInitiator, CancellationToken cancellationToken)
    {
        var introduction = JsonSerializer.SerializeToUtf8Bytes(new Introduction(LocalName), ProtocolJsonContext.Default.Introduction);
        var hello = WireProtocol.EncodeFrame(FrameType.Hello, WireProtocol.EncodeHello(new Hello()));
        byte[] opening = isInitiator ? [.. hello, .. WireProtocol.EncodeFrame(FrameType.Handshake, handshake.WriteFirst())] : hello;
        await stream.WriteAsync(opening, cancellationToken).ReportCancellationAsync(cancellationToken).ConfigureAwait(false);
        WireProtocol.CheckHello(await ReadPlainFrameAsync(FrameType.Hello, ProtocolError.MissingHello, cancellationToken).ConfigureAwait(false));

        byte[] remoteIntroduction;
        if (isInitiator)
        {
            remoteIntroduction = handshake.ReadSecond(await ReadHandshakeAsync().ConfigureAwait(false));
            await stream.WriteAsync(WireProtocol.EncodeFrame(FrameType.Handshake, handshake.WriteThird(introduction)), cancellationToken).ReportCancellationAsync(cancellationToken).ConfigureAwait(false);
        }
        else
        {
            handshake.ReadFirst(await ReadHandshakeAsync().ConfigureAwait(false));
            await stream.WriteAsync(WireProtocol.EncodeFrame(FrameType.Handshake, handshake.WriteSecond(introduction)), cancellationToken).ReportCancellationAsync(cancellationToken).ConfigureAwait(false);
            remoteIntroduction = handshake.ReadThird(await ReadHandshakeAsync().ConfigureAwait(false));
        }

        string? name;
        try
        {
            name = JsonSerializer.Deserialize(remoteIntroduction, ProtocolJsonContext.Default.Introduction)?.Name;
        }
        catch (JsonException)
        {
            name = null;
        }
        Device = new RemoteDevice(name ?? throw new ProtocolException(ProtocolError.MalformedFrame), handshake.RemoteIdentity!);
        binding = handshake.Binding;
        var (sendingKey, receivingKey) = handshake.Finish();
        sending = new NoiseCipher(sendingKey);
        receiving = new NoiseCipher(receivingKey);

        Task<byte[]> ReadHandshakeAsync() => ReadPlainFrameAsync(FrameType.Handshake, ProtocolError.MalformedFrame, cancellationToken);
    }

    /// <summary>Reads one frame that isn't encrypted and must have the given type.</summary>
    private async Task<byte[]> ReadPlainFrameAsync(FrameType expected, ProtocolError otherwise, CancellationToken cancellationToken)
    {
        var prefix = new byte[WireProtocol.FramePrefixLength];
        await ReadExactlyAsync(prefix, cancellationToken).ConfigureAwait(false);
        var (type, length) = WireProtocol.ReadFramePrefix(prefix);
        if (type != expected)
        {
            throw new ProtocolException(otherwise);
        }
        var value = new byte[length];
        await ReadExactlyAsync(value, cancellationToken).ConfigureAwait(false);
        return value;
    }

    /// <summary>
    /// Starts to check a code that the user copies from one device to the other. The exchange works
    /// only with the device at the other end of this connection.
    /// </summary>
    /// <param name="code">The code that this device shows, or that the user typed on it.</param>
    /// <param name="role">Whether the user typed the code on this device or reads it from here.</param>
    internal CodeExchange CreateCodeExchange(string code, CodeExchangeRole role)
    {
        ArgumentNullException.ThrowIfNull(code);
        return new CodeExchange(code, role, binding);
    }

    // Sending

    /// <summary>Sends a message and waits until all of it has been written to the network.</summary>
    /// <remarks>
    /// Messages sent from several threads at once have their chunks interleaved, and the
    /// receiver puts each message back together. Cancelling while bytes are being written closes
    /// the connection, because the other side could not make sense of what followed.
    /// </remarks>
    /// <exception cref="InvalidOperationException">
    /// <see cref="CloseAsync(CancellationToken)"/> was called before all of the message was sent.
    /// </exception>
    public async Task SendAsync(Message message, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(message);
        var id = unchecked((uint)Interlocked.Increment(ref lastMessageId));
        foreach (var (type, value) in WireProtocol.EncodeMessage(message, id))
        {
            // The other side stops reading messages once it has this side's goodbye, so
            // anything sent later would be lost without an error.
            lock (closingLock)
            {
                if (sentGoodbye)
                {
                    throw new InvalidOperationException("The connection is closed, so nothing more can be sent on it.");
                }
            }
            await SendFrameAsync(type, value, cancellationToken).ConfigureAwait(false);
        }
    }

    /// <summary>
    /// Tells the other side that this side has nothing more to send. The other side's
    /// <see cref="ReceiveAsync(IProgress{Transfer}?, CancellationToken)"/> then returns
    /// <see langword="null"/>.
    /// </summary>
    /// <remarks>
    /// Wait for your sends to finish first. A message that is still being sent when the
    /// connection closes does not arrive. This side can keep receiving after it closes. Calling it more than once has no further
    /// effect. Errors are ignored, because the other side may already have gone.
    /// </remarks>
    public async Task CloseAsync(CancellationToken cancellationToken = default)
    {
        lock (closingLock)
        {
            if (sentGoodbye)
            {
                return;
            }
            sentGoodbye = true;
        }
        try
        {
            await SendFrameAsync(FrameType.Goodbye, ReadOnlyMemory<byte>.Empty, cancellationToken).ConfigureAwait(false);
        }
        catch (Exception exception) when (exception is IOException or SocketException or ObjectDisposedException)
        {
        }
        ShutDownSendingIfDone();
    }

    /// <summary>
    /// Closes this side, then waits until the other side has said goodbye and ended its stream,
    /// or until <paramref name="timeout"/> has passed. The default timeout is ten seconds.
    /// </summary>
    /// <remarks>
    /// Messages that arrive while it waits are discarded, so don't call it while another thread is
    /// receiving.
    /// </remarks>
    /// <returns>
    /// Whether the other side read everything this side sent. It is <see langword="false"/> if the
    /// time ran out, the connection failed, or the other device pairs and this one didn't.
    /// </returns>
    public async Task<bool> FinishAsync(TimeSpan? timeout = null, CancellationToken cancellationToken = default)
    {
        using var timeoutSource = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeoutSource.CancelAfter(timeout ?? TimeSpan.FromSeconds(10));
        try
        {
            // Inside the time limit, because sending the goodbye waits for as long as the other
            // side isn't reading.
            await CloseAsync(timeoutSource.Token).ConfigureAwait(false);
            var saidGoodbye = false;
            try
            {
                while (await ReceiveAsync(cancellationToken: timeoutSource.Token).ConfigureAwait(false) is not null)
                {
                }
                saidGoodbye = true;
            }
            catch (ProtocolException exception) when (exception.Error != ProtocolError.EndedWithoutGoodbye)
            {
                // Closing a socket with unread data resets the connection, which can discard what
                // this side sent last. So read the rest without making sense of it.
            }
            var discard = new byte[16 * 1024];
            while (await reader.ReadAsync(discard, timeoutSource.Token).ConfigureAwait(false) > 0)
            {
            }
            return saidGoodbye && !receivedUnexpectedPairing;
        }
        catch (Exception exception) when (exception is OperationCanceledException or IOException or ProtocolException or SocketException or ObjectDisposedException)
        {
            cancellationToken.ThrowIfCancellationRequested();
            return false;
        }
    }

    /// <summary>
    /// Shuts down this side's sending half once both sides have said goodbye, so the other side
    /// reading the end of the stream knows this side has read everything it sent.
    /// </summary>
    private void ShutDownSendingIfDone()
    {
        lock (closingLock)
        {
            if (!sentGoodbye || !receivedGoodbye || sentEndOfStream)
            {
                return;
            }
            sentEndOfStream = true;
        }
        try
        {
            socket.Shutdown(SocketShutdown.Send);
        }
        catch (Exception exception) when (exception is SocketException or ObjectDisposedException)
        {
        }
    }

    private async Task SendFrameAsync(FrameType type, ReadOnlyMemory<byte> value, CancellationToken cancellationToken)
    {
        // Records are numbered, so they must be written in the order they are encrypted.
        await writeLock.WaitAsync(cancellationToken).ConfigureAwait(false);
        var length = WireProtocol.FramePrefixLength + value.Length;
        var records = ArrayPool<byte>.Shared.Rent(length + (((length / WireProtocol.MaximumRecordContent) + 1) * (2 + NoiseCipher.TagLength)));
        try
        {
            var count = EncryptFrame(type, value.Span, records);
            await stream.WriteAsync(records.AsMemory(0, count), cancellationToken).ReportCancellationAsync(cancellationToken).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            // Part of a record may have been written. The other side couldn't decrypt anything
            // sent after it.
            socket.Dispose();
            throw;
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(records);
            writeLock.Release();
        }
    }

    /// <summary>
    /// Encrypts a frame as records, each with a two-byte length, and returns the number of bytes
    /// written to <paramref name="destination"/>.
    /// </summary>
    private int EncryptFrame(FrameType type, ReadOnlySpan<byte> value, Span<byte> destination)
    {
        var frame = ArrayPool<byte>.Shared.Rent(WireProtocol.FramePrefixLength + value.Length);
        WireProtocol.WriteFramePrefix(frame, type, value.Length);
        value.CopyTo(frame.AsSpan(WireProtocol.FramePrefixLength));
        ReadOnlySpan<byte> remaining = frame.AsSpan(0, WireProtocol.FramePrefixLength + value.Length);
        var written = 0;
        while (!remaining.IsEmpty)
        {
            var part = remaining[..Math.Min(remaining.Length, WireProtocol.MaximumRecordContent)];
            var sealedLength = part.Length + NoiseCipher.TagLength;
            BinaryPrimitives.WriteUInt16BigEndian(destination[written..], (ushort)sealedLength);
            sending!.Seal(part, destination.Slice(written + 2, sealedLength));
            written += 2 + sealedLength;
            remaining = remaining[part.Length..];
        }
        ArrayPool<byte>.Shared.Return(frame);
        return written;
    }

    // Receiving

    /// <summary>Waits for the next complete message.</summary>
    /// <param name="progress">Told each time more of a message's content arrives, and when all of it has.</param>
    /// <param name="cancellationToken">Cancels waiting. The connection cannot be used after a cancelled receive.</param>
    /// <returns>The message, or <see langword="null"/> once the other side has said goodbye.</returns>
    /// <exception cref="ProtocolException">
    /// The other side broke the protocol, including when its stream ended without a goodbye.
    /// </exception>
    public async Task<Message?> ReceiveAsync(IProgress<Transfer>? progress = null, CancellationToken cancellationToken = default)
    {
        await readLock.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            while (await ReadFrameAsync(cancellationToken).ConfigureAwait(false) is var (type, value))
            {
                if (type == FrameType.Pairing)
                {
                    receivedUnexpectedPairing = true;
                    if (IsPairingRequest(value.Span))
                    {
                        await TryRefusePairingAsync(PairingError.NotPaired, cancellationToken).ConfigureAwait(false);
                    }
                    throw new ProtocolException(ProtocolError.UnexpectedPairing);
                }
                var message = assembler.Add(type, value.Span, out var transfer);
                progress?.Report(transfer);
                if (message is not null)
                {
                    return message;
                }
            }
            return null;
        }
        finally
        {
            readLock.Release();
        }
    }

    /// <summary>
    /// Reads the next frame, or returns <see langword="null"/> once the other side has said goodbye.
    /// The value is valid until the next read. The caller must hold <see cref="readLock"/>.
    /// </summary>
    private async Task<(FrameType Type, ReadOnlyMemory<byte> Value)?> ReadFrameAsync(CancellationToken cancellationToken)
    {
        if (ReceivedGoodbye)
        {
            return null;
        }
        await DecryptAtLeastAsync(WireProtocol.FramePrefixLength, cancellationToken).ConfigureAwait(false);
        var (type, length) = WireProtocol.ReadFramePrefix(decrypted.AsSpan(decryptedStart));
        await DecryptAtLeastAsync(WireProtocol.FramePrefixLength + length, cancellationToken).ConfigureAwait(false);
        var start = decryptedStart + WireProtocol.FramePrefixLength;
        decryptedStart = start + length;
        if (type != FrameType.Goodbye)
        {
            return (type, decrypted.AsMemory(start, length));
        }
        lock (closingLock)
        {
            receivedGoodbye = true;
        }
        ShutDownSendingIfDone();
        return null;
    }

    /// <summary>
    /// Reads and decrypts records until at least <paramref name="count"/> decrypted bytes are waiting.
    /// </summary>
    private async Task DecryptAtLeastAsync(int count, CancellationToken cancellationToken)
    {
        while (decryptedEnd - decryptedStart < count)
        {
            await ReadExactlyAsync(record.AsMemory(0, 2), cancellationToken).ConfigureAwait(false);
            int length = BinaryPrimitives.ReadUInt16BigEndian(record);
            await ReadExactlyAsync(record.AsMemory(0, length), cancellationToken).ConfigureAwait(false);

            Decrypt(record.AsSpan(0, length), count);
        }
    }

    /// <summary>Adds a record's contents to the decrypted bytes, making room for at least <paramref name="count"/> of them.</summary>
    private void Decrypt(ReadOnlySpan<byte> encrypted, int count)
    {
        var contentLength = Math.Max(0, encrypted.Length - NoiseCipher.TagLength);
        if (decryptedEnd + contentLength > decrypted.Length)
        {
            var waiting = decrypted.AsSpan(decryptedStart, decryptedEnd - decryptedStart);
            var needed = Math.Max(count, waiting.Length + contentLength) + ushort.MaxValue;
            var target = needed > decrypted.Length ? new byte[needed] : decrypted;
            waiting.CopyTo(target);
            (decrypted, decryptedStart, decryptedEnd) = (target, 0, waiting.Length);
        }
        receiving!.Open(encrypted, decrypted.AsSpan(decryptedEnd, contentLength));
        decryptedEnd += contentLength;
    }

    private bool ReceivedGoodbye
    {
        get
        {
            lock (closingLock)
            {
                return receivedGoodbye;
            }
        }
    }

    /// <summary>Reads messages until the other side says goodbye.</summary>
    public async IAsyncEnumerable<Message> ReceiveAllAsync([EnumeratorCancellation] CancellationToken cancellationToken = default)
    {
        while (await ReceiveAsync(cancellationToken: cancellationToken).ConfigureAwait(false) is { } message)
        {
            yield return message;
        }
    }

    private async Task ReadExactlyAsync(Memory<byte> buffer, CancellationToken cancellationToken)
    {
        try
        {
            await reader.ReadExactlyAsync(buffer, cancellationToken).ReportCancellationAsync(cancellationToken).ConfigureAwait(false);
        }
        catch (EndOfStreamException)
        {
            throw new ProtocolException(ProtocolError.EndedWithoutGoodbye);
        }
    }

    // Pairing

    /// <summary>
    /// Pairs with the device this one connected to, which must call <see cref="PairingHost.AdmitAsync"/>.
    /// </summary>
    /// <remarks>
    /// <para>
    /// Call it once, before you send or receive messages. If the devices already trust each other it
    /// returns straight away. Otherwise the other device shows a code, and <paramref name="code"/> is
    /// called to ask the user for it. After a wrong code it is called again, up to three times in all.
    /// </para>
    /// <para>
    /// When it returns, the other device has proved that it is one that the user paired with. If it
    /// throws, the connection is closed and must not be used.
    /// </para>
    /// <code>
    /// await using var connection = await communicator.ConnectAsync(peer);
    /// var device = await connection.PairAsync(trustedDevices, (request, cancellationToken) =>
    ///     AskUserAsync($"Enter the code shown on {request.Device.Name}", cancellationToken));
    /// </code>
    /// </remarks>
    /// <param name="trustedDevices">The devices to connect to without a code. A device that pairs is added.</param>
    /// <param name="code">Returns the code that the user typed. Throw from it if the user gives up. Its token is cancelled if the other device stops first.</param>
    /// <param name="cancellationToken">Cancels pairing.</param>
    /// <returns>The device at the other end.</returns>
    /// <exception cref="PairingException">The devices didn't pair.</exception>
    /// <exception cref="ProtocolException">The other side broke the protocol.</exception>
    public async Task<TrustedDevice> PairAsync(
        TrustedDevices trustedDevices,
        Func<CodeRequest, CancellationToken, Task<string>> code,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(trustedDevices);
        ArgumentNullException.ThrowIfNull(code);
        try
        {
            return await PairAsClientAsync(trustedDevices, code, cancellationToken).ConfigureAwait(false);
        }
        catch
        {
            await FinishAfterFailureAsync(cancellationToken).ConfigureAwait(false);
            throw;
        }
    }

    /// <summary>Pairs without asking the user for a code, which works only if the devices trust each other.</summary>
    /// <exception cref="PairingException">The other device doesn't trust this one, or didn't answer properly.</exception>
    private async Task PairWithoutCodeAsync(TrustedDevices trustedDevices, CancellationToken cancellationToken)
    {
        try
        {
            await PairAsClientAsync(trustedDevices, code: null, cancellationToken).ConfigureAwait(false);
        }
        catch
        {
            await FinishAfterFailureAsync(cancellationToken).ConfigureAwait(false);
            throw;
        }
    }

    private async Task<TrustedDevice> PairAsClientAsync(
        TrustedDevices trustedDevices,
        Func<CodeRequest, CancellationToken, Task<string>>? code,
        CancellationToken cancellationToken)
    {
        var isTrusted = trustedDevices.Contains(Device.Identity);
        await SendPairingAsync(new() { Type = PairingMessage.Request, Trusted = isTrusted, CanEnterCode = code is null ? false : null }, cancellationToken).ConfigureAwait(false);
        var reply = await ReceivePairingAsync(Pairing.ReplyTimeout, cancellationToken).ConfigureAwait(false);
        // A device that this one doesn't trust can't let itself off showing a code.
        if (reply.Type == PairingMessage.Accepted && isTrusted && trustedDevices.TryRecognize(Device, out var trusted))
        {
            return trusted;
        }
        if (reply is not { Type: PairingMessage.CodeNeeded, AttemptsLeft: > 0 })
        {
            throw new ProtocolException(ProtocolError.MalformedFrame);
        }

        if (code is null)
        {
            throw new PairingException(PairingError.NotTrusted);
        }

        var request = new CodeRequest(Device, Math.Min(reply.AttemptsLeft.Value, Pairing.AttemptsPerCode), IsRetry: false);
        while (true)
        {
            var (exchange, share) = await ExchangeSharesAsync(request, code, cancellationToken).ConfigureAwait(false);
            var proof = exchange.CreateProof(share);
            await SendPairingAsync(new() { Type = PairingMessage.Proof, Value = proof.Value.ToArray() }, cancellationToken).ConfigureAwait(false);
            reply = await ReceivePairingAsync(Pairing.ReplyTimeout, cancellationToken).ConfigureAwait(false);
            if (reply.Type != PairingMessage.WrongCode)
            {
                return proof.Matches(reply.ValueOf(PairingMessage.Proof))
                    ? trustedDevices.Trust(Device)
                    : throw new PairingException(PairingError.Unverified);
            }
            // A device that pretends to be the host gets one guess at the code for each code the user
            // types, so don't let it ask for more of them than a real one would.
            request = request with { AttemptsLeft = Math.Min(reply.AttemptsLeft!.Value, request.AttemptsLeft - 1), IsRetry = true };
            if (request.AttemptsLeft <= 0)
            {
                throw new PairingException(PairingError.TooManyWrongCodes);
            }
        }
    }

    /// <summary>
    /// Asks for a code and swaps shares. Keeps reading while the user types, to notice at once if the
    /// host stops.
    /// </summary>
    private async Task<(CodeExchange Exchange, byte[] Share)> ExchangeSharesAsync(
        CodeRequest request,
        Func<CodeRequest, CancellationToken, Task<string>> code,
        CancellationToken cancellationToken)
    {
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        var reading = ReceivePairingAsync(stop.Token);
        try
        {
            string typed;
            try
            {
                var typing = code(request, stop.Token);
                if (await Task.WhenAny(reading, typing).ConfigureAwait(false) == reading)
                {
                    // Throws the reason if the host stopped. Nothing else should arrive yet.
                    await reading.ConfigureAwait(false);
                    throw new ProtocolException(ProtocolError.MalformedFrame);
                }
                typed = await typing.ConfigureAwait(false);
            }
            catch when (!reading.IsCompleted)
            {
                // The user gave up. The read is cancelled after this.
                await CloseAsync(cancellationToken).ConfigureAwait(false);
                throw;
            }
            var exchange = CreateCodeExchange(Pairing.Digits(typed), CodeExchangeRole.TypesCode);
            await SendPairingAsync(new() { Type = PairingMessage.Share, Value = exchange.Share.ToArray() }, cancellationToken).ConfigureAwait(false);
            var reply = await reading.WaitAsync(Pairing.ReplyTimeout, cancellationToken).ConfigureAwait(false);
            return (exchange, reply.ValueOf(PairingMessage.Share));
        }
        catch (TimeoutException)
        {
            throw new ProtocolException(ProtocolError.HandshakeTimedOut);
        }
        finally
        {
            await stop.CancelAsync().ConfigureAwait(false);
            await ((Task)reading).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        }
    }

    internal Task SendPairingAsync(PairingMessage message, CancellationToken cancellationToken = default) =>
        SendFrameAsync(FrameType.Pairing, message.Encode(), cancellationToken);

    /// <summary>Tells the other device why this one won't pair, if the connection still works.</summary>
    internal async Task TryRefusePairingAsync(PairingError reason, CancellationToken cancellationToken)
    {
        try
        {
            await SendPairingAsync(PairingMessage.Refuse(reason), cancellationToken).ConfigureAwait(false);
        }
        // InvalidOperationException means that this side has said goodbye already.
        catch (Exception exception) when (exception is IOException or SocketException or ObjectDisposedException or InvalidOperationException)
        {
        }
    }

    private static bool IsPairingRequest(ReadOnlySpan<byte> value)
    {
        try
        {
            return PairingMessage.Decode(value).Type == PairingMessage.Request;
        }
        catch (Exception exception) when (exception is PairingException or ProtocolException)
        {
            return false;
        }
    }

    /// <summary>Waits for the next pairing frame.</summary>
    /// <exception cref="PairingException">The other side refused to pair, said goodbye, or sent a message instead.</exception>
    internal async Task<PairingMessage> ReceivePairingAsync(CancellationToken cancellationToken = default)
    {
        await readLock.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            if (await ReadFrameAsync(cancellationToken).ConfigureAwait(false) is not var (type, value))
            {
                throw new PairingException(PairingError.Stopped);
            }
            return type switch
            {
                FrameType.Pairing => PairingMessage.Decode(value.Span),
                FrameType.Header or FrameType.Chunk => throw new PairingException(PairingError.NotPaired),
                _ => throw new ProtocolException(ProtocolError.MalformedFrame),
            };
        }
        finally
        {
            readLock.Release();
        }
    }

    internal async Task<PairingMessage> ReceivePairingAsync(TimeSpan timeout, CancellationToken cancellationToken)
    {
        using var source = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        source.CancelAfter(timeout);
        try
        {
            return await ReceivePairingAsync(source.Token).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            throw new ProtocolException(ProtocolError.HandshakeTimedOut);
        }
    }

    /// <summary>Closes a connection that couldn't pair, without hiding the reason.</summary>
    internal async Task FinishAfterFailureAsync(CancellationToken cancellationToken)
    {
        try
        {
            await FinishAsync(Pairing.ClosingTimeout, cancellationToken).ConfigureAwait(false);
        }
        catch (Exception exception) when (exception is OperationCanceledException or PairingException)
        {
        }
    }

    /// <summary>
    /// Closes the socket. Call <see cref="FinishAsync(TimeSpan?, CancellationToken)"/> first to
    /// end the connection cleanly.
    /// </summary>
    public async ValueTask DisposeAsync()
    {
        await stream.DisposeAsync().ConfigureAwait(false);
        writeLock.Dispose();
        readLock.Dispose();
        sending?.Dispose();
        receiving?.Dispose();
    }

    /// <summary>The other side's name.</summary>
    public override string ToString() => Device.Name;
}
