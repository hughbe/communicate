using System.Buffers;
using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;
using System.Runtime.CompilerServices;

namespace Communicate;

/// <summary>
/// A connection to another communicator that sends and receives <see cref="Message"/> values.
/// </summary>
/// <remarks>
/// <para>
/// A connection has introduced itself to the other side by the time you get it. When this
/// side has nothing more to send, call <see cref="CloseAsync(CancellationToken)"/>, keep
/// receiving until <see cref="ReceiveAsync(IProgress{Transfer}?, CancellationToken)"/> returns
/// <see langword="null"/>, then call <see cref="FinishAsync(TimeSpan?, CancellationToken)"/>
/// and dispose the connection. A <see cref="Communicator.PublishAsync"/> handler only needs to
/// return: the communicator finishes the connection for you.
/// </para>
/// <para>
/// Several threads can send at once. Only one may receive at a time.
/// </para>
/// <code>
/// await using var connection = await Connection.ConnectAsync("192.168.1.20", 49152);
/// await connection.SendAsync(Message.FromText("Hello"));
/// await connection.CloseAsync();
/// await foreach (var message in connection.ReceiveAllAsync())
/// {
///     Console.WriteLine(message.Text ?? message.ToString());
/// }
/// await connection.FinishAsync();
/// </code>
/// </remarks>
public sealed class Connection : IAsyncDisposable
{
    private readonly Socket socket;
    private readonly NetworkStream stream;
    private readonly SemaphoreSlim writeLock = new(1, 1);
    private readonly SemaphoreSlim readLock = new(1, 1);
    private readonly MessageAssembler assembler;
    private readonly byte[] prefix = new byte[WireProtocol.FramePrefixLength];
    private readonly object closingLock = new();
    private int lastMessageId;
    private bool sentGoodbye;
    private bool receivedGoodbye;
    private bool sentEndOfStream;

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
        LocalName = localName;
        RemoteEndPoint = socket.RemoteEndPoint;
    }

    /// <summary>The name the other side sees for this device.</summary>
    public string LocalName { get; }

    /// <summary>The address of the other side.</summary>
    public EndPoint? RemoteEndPoint { get; }

    /// <summary>
    /// How the other side introduced itself. <see langword="null"/> until the first call to
    /// <see cref="ReceiveAsync(IProgress{Transfer}?, CancellationToken)"/> reads its hello.
    /// </summary>
    public Hello? Peer { get; private set; }

    /// <summary>Connects to a host name or IP address and port.</summary>
    /// <param name="host">The other device's host name or IP address.</param>
    /// <param name="port">The port the other device listens on.</param>
    /// <param name="localName">The name the other side sees for this device. Defaults to the computer name.</param>
    /// <param name="maximumMessageSize">The largest message content this side accepts, in bytes.</param>
    /// <param name="cancellationToken">Cancels connecting.</param>
    public static async Task<Connection> ConnectAsync(
        string host,
        int port,
        string? localName = null,
        long maximumMessageSize = MessageAssembler.DefaultMaximumContentLength,
        CancellationToken cancellationToken = default)
    {
        var socket = new Socket(SocketType.Stream, ProtocolType.Tcp);
        try
        {
            await socket.ConnectAsync(host, port, cancellationToken).ConfigureAwait(false);
            return await OpenAsync(socket, localName ?? Communicator.DefaultName, maximumMessageSize, cancellationToken).ConfigureAwait(false);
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
    /// <param name="maximumMessageSize">The largest message content this side accepts, in bytes.</param>
    /// <param name="cancellationToken">Cancels connecting.</param>
    public static async Task<Connection> ConnectAsync(
        IReadOnlyList<IPAddress> addresses,
        int port,
        string? localName = null,
        long maximumMessageSize = MessageAssembler.DefaultMaximumContentLength,
        CancellationToken cancellationToken = default)
    {
        var socket = new Socket(SocketType.Stream, ProtocolType.Tcp);
        try
        {
            await socket.ConnectAsync(addresses.ToArray(), port, cancellationToken).ConfigureAwait(false);
            return await OpenAsync(socket, localName ?? Communicator.DefaultName, maximumMessageSize, cancellationToken).ConfigureAwait(false);
        }
        catch
        {
            socket.Dispose();
            throw;
        }
    }

    /// <summary>Wraps a connected socket and sends this side's hello.</summary>
    internal static async Task<Connection> OpenAsync(Socket socket, string localName, long maximumMessageSize, CancellationToken cancellationToken)
    {
        var connection = new Connection(socket, localName, maximumMessageSize);
        await connection.SendFrameAsync(FrameType.Hello, WireProtocol.EncodeHello(new Hello(localName)), cancellationToken).ConfigureAwait(false);
        return connection;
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
    /// When it returns without timing out, the other side has read everything this side sent.
    /// Messages that arrive while it waits are discarded, so don't call it while another
    /// thread is receiving.
    /// </remarks>
    public async Task FinishAsync(TimeSpan? timeout = null, CancellationToken cancellationToken = default)
    {
        using var timeoutSource = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeoutSource.CancelAfter(timeout ?? TimeSpan.FromSeconds(10));
        try
        {
            // Inside the time limit, because sending the goodbye waits for as long as the other
            // side isn't reading.
            await CloseAsync(timeoutSource.Token).ConfigureAwait(false);
            while (await ReceiveAsync(cancellationToken: timeoutSource.Token).ConfigureAwait(false) is not null)
            {
            }
            var discard = new byte[16 * 1024];
            while (await stream.ReadAsync(discard, timeoutSource.Token).ConfigureAwait(false) > 0)
            {
            }
        }
        catch (Exception exception) when (exception is OperationCanceledException or IOException or ProtocolException or SocketException or ObjectDisposedException)
        {
            cancellationToken.ThrowIfCancellationRequested();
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
        var framePrefix = new byte[WireProtocol.FramePrefixLength];
        WireProtocol.WriteFramePrefix(framePrefix, type, value.Length);
        await writeLock.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            await stream.WriteAsync(framePrefix, cancellationToken).ConfigureAwait(false);
            if (!value.IsEmpty)
            {
                await stream.WriteAsync(value, cancellationToken).ConfigureAwait(false);
            }
        }
        catch (OperationCanceledException)
        {
            // Part of the frame may have been written. Anything sent after it would be read as
            // the rest of this frame.
            socket.Dispose();
            throw;
        }
        finally
        {
            writeLock.Release();
        }
    }

    // Receiving

    /// <summary>Waits for the next complete message.</summary>
    /// <param name="progress">Told each time more of a message's content arrives.</param>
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
            while (!ReceivedGoodbye)
            {
                await ReadExactlyAsync(prefix, cancellationToken).ConfigureAwait(false);
                var typeByte = prefix[0];
                var length = BinaryPrimitives.ReadUInt32BigEndian(prefix.AsSpan(1));
                if (!Enum.IsDefined((FrameType)typeByte))
                {
                    throw new ProtocolException(ProtocolError.UnknownFrameType, typeByte);
                }
                var type = (FrameType)typeByte;
                var limit = type == FrameType.Chunk ? WireProtocol.MaximumChunkSize : WireProtocol.MaximumHeaderSize;
                if (length > limit)
                {
                    throw new ProtocolException(ProtocolError.MessageTooLarge);
                }

                var value = ArrayPool<byte>.Shared.Rent((int)length);
                try
                {
                    await ReadExactlyAsync(value.AsMemory(0, (int)length), cancellationToken).ConfigureAwait(false);
                    if (type == FrameType.Goodbye && Peer is not null)
                    {
                        lock (closingLock)
                        {
                            receivedGoodbye = true;
                        }
                        ShutDownSendingIfDone();
                        break;
                    }
                    if (HandleFrame(type, value.AsSpan(0, (int)length), out var transfer) is { } message)
                    {
                        return message;
                    }
                    if (transfer is not null)
                    {
                        progress?.Report(transfer);
                    }
                }
                finally
                {
                    ArrayPool<byte>.Shared.Return(value);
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
    /// Handles one frame. Returns a message when the frame completes one, and otherwise sets
    /// <paramref name="transfer"/> when a message made progress.
    /// </summary>
    private Message? HandleFrame(FrameType type, ReadOnlySpan<byte> value, out Transfer? transfer)
    {
        transfer = null;
        if (Peer is null)
        {
            Peer = type == FrameType.Hello
                ? WireProtocol.DecodeHello(value)
                : throw new ProtocolException(ProtocolError.MissingHello);
            return null;
        }
        return assembler.Add(type, value, out transfer);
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
            await stream.ReadExactlyAsync(buffer, cancellationToken).ConfigureAwait(false);
        }
        catch (EndOfStreamException)
        {
            throw new ProtocolException(ProtocolError.EndedWithoutGoodbye);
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
    }

    /// <summary>The other side's name if its hello has arrived, otherwise its address.</summary>
    public override string ToString() => Peer?.Name ?? RemoteEndPoint?.ToString() ?? "Connection";
}
