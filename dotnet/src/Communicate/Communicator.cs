using System.Net;
using System.Net.Sockets;
using System.Runtime.CompilerServices;
using System.Threading.Channels;
using Communicate.Discovery;

namespace Communicate;

/// <summary>Options for <see cref="Communicator.HostAsync"/>.</summary>
public sealed record HostOptions
{
    /// <summary>The TCP port to listen on. 0, the default, picks a free port.</summary>
    public int Port { get; init; }

    /// <summary>Key-value pairs to publish in the Bonjour TXT record.</summary>
    public IReadOnlyDictionary<string, string>? TxtRecord { get; init; }

    /// <summary>
    /// Whether to advertise the service with Bonjour, so that other devices can find it. Defaults to
    /// <see langword="true"/>, which needs Windows 10 or later. Turn it off on other operating systems,
    /// or to accept connections only from devices that know this device's address.
    /// </summary>
    public bool Advertise { get; init; } = true;

    /// <summary>Called once the listener is ready, with the port it listens on.</summary>
    public Action<int>? Listening { get; init; }

    /// <summary>
    /// Called when a connection ends because the handler threw an exception, or because the other
    /// device didn't finish the handshake. The device is <see langword="null"/> in the second case.
    /// Nothing else reports these exceptions. It can be called on several threads at once.
    /// </summary>
    public Action<RemoteDevice?, Exception>? ConnectionFailed { get; init; }
}

/// <summary>
/// Accepts connections from other devices, finds other devices, and connects to them.
/// </summary>
/// <remarks>
/// <code>
/// var communicator = new Communicator("chat");
///
/// // Accept connections and print what arrives.
/// await communicator.HostAsync(async (connection, cancellationToken) =>
/// {
///     await foreach (var message in connection.ReceiveAllAsync(cancellationToken))
///     {
///         Console.WriteLine($"{connection}: {message.Text ?? message.ToString()}");
///     }
/// }, cancellationToken: cancellationToken);
/// </code>
/// Discovery uses the DNS-SD functions built into Windows 10 and later. On other operating
/// systems, <see cref="BrowseAsync"/> and advertising throw
/// <see cref="PlatformNotSupportedException"/>, and you can still connect by address.
/// </remarks>
/// <param name="serviceType">The Bonjour service type. Every device that should find this one must use the same type.</param>
/// <param name="name">The name other devices see. Defaults to <see cref="DefaultName"/>.</param>
/// <param name="identity">
/// The key that proves who this device is. The default is a new one, which other devices can't
/// recognize after the app quits.
/// </param>
public sealed class Communicator(ServiceType serviceType, string? name = null, DeviceIdentity? identity = null)
{
    /// <summary>This computer's name.</summary>
    public static string DefaultName => Environment.MachineName;

    /// <summary>The Bonjour service type to advertise and browse for.</summary>
    public ServiceType ServiceType { get; } = serviceType;

    /// <summary>The name other devices see, in Bonjour and on each connection.</summary>
    public string Name { get; } = name ?? DefaultName;

    /// <summary>The key that proves who this device is on each connection.</summary>
    public DeviceIdentity Identity { get; } = identity ?? new DeviceIdentity();

    /// <summary>
    /// The largest message content this side accepts, in bytes. A connection to a device that
    /// tries to send more fails with <see cref="ProtocolError.MessageTooLarge"/>. A message is held in
    /// memory until all of it has arrived, and one of more than about 2 GB can't be received at all.
    /// </summary>
    public long MaximumMessageSize { get; init; } = DefaultMaximumMessageSize;

    /// <summary>The default for <see cref="MaximumMessageSize"/>, which is 256 MB.</summary>
    public const long DefaultMaximumMessageSize = 256L << 20;

    /// <summary>
    /// Listens for connections, advertises them with Bonjour, and calls <paramref name="handler"/>
    /// for each connection that arrives. Runs until <paramref name="cancellationToken"/> is
    /// cancelled, and then throws <see cref="OperationCanceledException"/>.
    /// </summary>
    /// <remarks>
    /// When a handler returns, its connection says goodbye if the handler did not, waits up to
    /// ten seconds for the other side to finish too, and is then disposed. An exception thrown by a
    /// handler ends that connection only, and is passed to <see cref="HostOptions.ConnectionFailed"/>.
    /// To the other device it looks as if the connection dropped.
    /// </remarks>
    /// <param name="handler">Handles one connection. Its token is cancelled when hosting stops.</param>
    /// <param name="options">The port, TXT record and other settings.</param>
    /// <param name="cancellationToken">Stops hosting and cancels every handler.</param>
    public async Task HostAsync(
        Func<Connection, CancellationToken, Task> handler,
        HostOptions? options = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(handler);
        options ??= new HostOptions();

        // Accept both IPv6 and IPv4 where IPv6 is turned on, and otherwise IPv4.
        using var listener = new TcpListener(Socket.OSSupportsIPv6 ? IPAddress.IPv6Any : IPAddress.Any, options.Port);
        if (Socket.OSSupportsIPv6)
        {
            listener.Server.DualMode = true;
        }
        listener.Start();
        var port = ((IPEndPoint)listener.LocalEndpoint).Port;

        await using var advertisement = options.Advertise
            ? await RegisterAsync(port, options.TxtRecord, cancellationToken).ConfigureAwait(false)
            : null;
        options.Listening?.Invoke(port);

        var handlers = new List<Task>();
        try
        {
            while (true)
            {
                var socket = await listener.AcceptSocketAsync(cancellationToken).ReportCancellationAsync(cancellationToken).ConfigureAwait(false);
                handlers.RemoveAll(task => task.IsCompleted);
                handlers.Add(HandleAsync(socket, handler, options.ConnectionFailed, cancellationToken));
            }
        }
        finally
        {
            listener.Stop();
            await Task.WhenAll(handlers).ConfigureAwait(false);
        }
    }

    private async Task HandleAsync(Socket socket, Func<Connection, CancellationToken, Task> handler, Action<RemoteDevice?, Exception>? failed, CancellationToken cancellationToken)
    {
        RemoteDevice? device = null;
        try
        {
            await using var connection = await Connection.OpenAsync(socket, isInitiator: false, Name, Identity, MaximumMessageSize, cancellationToken).ConfigureAwait(false);
            device = connection.Device;
            await handler(connection, cancellationToken).ConfigureAwait(false);
            await connection.FinishAsync(cancellationToken: cancellationToken).ConfigureAwait(false);
        }
#pragma warning disable CA1031 // One connection's failure must not stop the listener.
        catch (Exception exception)
#pragma warning restore CA1031
        {
            socket.Dispose();
            if (exception is not OperationCanceledException || !cancellationToken.IsCancellationRequested)
            {
                failed?.Invoke(device, exception);
            }
        }
    }

    private async Task<IAsyncDisposable> RegisterAsync(int port, IReadOnlyDictionary<string, string>? txtRecord, CancellationToken cancellationToken)
    {
        if (!OperatingSystem.IsWindowsVersionAtLeast(10))
        {
            throw new PlatformNotSupportedException("Advertising with Bonjour needs Windows 10 or later. Set HostOptions.Advertise to false, and connect to this device by its address.");
        }
        return await DnsServiceDiscovery.RegisterAsync(Name, ServiceType, port, txtRecord, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// Looks for other communicators with the same service type. Yields the full list of peers,
    /// sorted by name, every time it changes, until <paramref name="cancellationToken"/> is cancelled.
    /// </summary>
    /// <exception cref="PlatformNotSupportedException">This is not Windows 10 or later.</exception>
    public async IAsyncEnumerable<IReadOnlyList<Peer>> BrowseAsync([EnumeratorCancellation] CancellationToken cancellationToken = default)
    {
        if (!OperatingSystem.IsWindowsVersionAtLeast(10))
        {
            throw new PlatformNotSupportedException(DnsServiceDiscovery.UnsupportedMessage);
        }

        var updates = Channel.CreateUnbounded<IReadOnlyList<Peer>>(new UnboundedChannelOptions { SingleReader = true });
        using var browser = DnsServiceDiscovery.Browse(ServiceType, peers => updates.Writer.TryWrite(peers));
        await foreach (var peers in updates.Reader.ReadAllAsync(cancellationToken).ConfigureAwait(false))
        {
            yield return peers;
        }
    }

    /// <summary>Connects to a peer found by <see cref="BrowseAsync"/>.</summary>
    public Task<Connection> ConnectAsync(Peer peer, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(peer);
        return peer.Addresses.Count > 0
            ? Connection.ConnectAsync(peer.Addresses, peer.Port, Name, Identity, MaximumMessageSize, cancellationToken)
            : Connection.ConnectAsync(peer.HostName, peer.Port, Name, Identity, MaximumMessageSize, cancellationToken);
    }

    /// <summary>Connects to a host name or IP address and port, for peers that Bonjour cannot see.</summary>
    public Task<Connection> ConnectAsync(string host, int port, CancellationToken cancellationToken = default) =>
        Connection.ConnectAsync(host, port, Name, Identity, MaximumMessageSize, cancellationToken);
}
