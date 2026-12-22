using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net;
using System.Net.Sockets;

namespace Communicate.Tests;

public class ReconnectionTests
{
    private static readonly TimeSpan Limit = TimeSpan.FromSeconds(20);
    private static readonly ReconnectionPolicy Quick = new() { MaximumAttempts = 200, AttemptTimeout = TimeSpan.FromSeconds(5), MaximumDelay = TimeSpan.FromMilliseconds(20) };

    private readonly DeviceIdentity serverIdentity = new();
    private readonly DeviceIdentity clientIdentity = new();
    private readonly TrustedDevices serverTrusts = new();
    private readonly TrustedDevices clientTrusts = new();

    public ReconnectionTests()
    {
        serverTrusts.Add(new TrustedDevice(clientIdentity.PublicIdentity, "Client", DateTimeOffset.Now, null));
        clientTrusts.Add(new TrustedDevice(serverIdentity.PublicIdentity, "Server", DateTimeOffset.Now, null));
    }

    /// <summary>Passes bytes between a client and a server on this machine, and cuts them off when told to.</summary>
    private sealed class Relay : IAsyncDisposable
    {
        private readonly TcpListener listener = new(IPAddress.Loopback, 0);
        private readonly ConcurrentBag<Socket> sockets = [];
        private readonly Task accepting;
        private int accepted;

        public Relay(int target)
        {
            Target = target;
            listener.Start();
            accepting = AcceptAsync();
        }

        /// <summary>Whether to end new connections at once.</summary>
        public volatile bool Blocked;

        public int Target { get; set; }

        public int Port => ((IPEndPoint)listener.LocalEndpoint).Port;

        public int Accepted => Volatile.Read(ref accepted);

        public void Cut(bool blocked = false)
        {
            Blocked = blocked;
            while (sockets.TryTake(out var socket))
            {
                socket.Dispose();
            }
        }

        public async ValueTask DisposeAsync()
        {
            listener.Stop();
            Cut();
            await accepting.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        }

        private async Task AcceptAsync()
        {
            while (true)
            {
                var client = await listener.AcceptSocketAsync();
                Interlocked.Increment(ref accepted);
                if (Blocked)
                {
                    client.Dispose();
                    continue;
                }
                var server = new Socket(SocketType.Stream, ProtocolType.Tcp);
                sockets.Add(client);
                sockets.Add(server);
                await server.ConnectAsync(IPAddress.Loopback, Target);
                _ = PipeAsync(client, server);
                _ = PipeAsync(server, client);
            }
        }

        private static async Task PipeAsync(Socket source, Socket destination)
        {
            var buffer = new byte[64 * 1024];
            try
            {
                while (await source.ReceiveAsync(buffer) is > 0 and var count)
                {
                    await destination.SendAsync(buffer.AsMemory(0, count));
                }
                destination.Shutdown(SocketShutdown.Send);
            }
            catch (Exception exception) when (exception is SocketException or ObjectDisposedException)
            {
            }
        }
    }

    /// <summary>A server that trusts the client and echoes messages.</summary>
    private sealed class Echo : IAsyncDisposable
    {
        private readonly CancellationTokenSource stop = new();
        private Task server = Task.CompletedTask;

        public int Port { get; private set; }

        /// <summary>How many times the server has shown a code or stopped showing one.</summary>
        public int CodeChanges;

        public static async Task<Echo> StartAsync(DeviceIdentity identity, TrustedDevices devices)
        {
            var echo = new Echo();
            var pairing = new PairingHost(devices);
            pairing.RequestsChanged += (_, _) => Interlocked.Increment(ref echo.CodeChanges);
            var ready = new TaskCompletionSource<int>();
            echo.server = new Communicator("test", "Server", identity).HostAsync(
                async (connection, cancellationToken) =>
                {
                    await pairing.AdmitAsync(connection, cancellationToken);
                    await foreach (var message in connection.ReceiveAllAsync(cancellationToken))
                    {
                        await connection.SendAsync(message, cancellationToken);
                    }
                },
                new HostOptions { Advertise = false, Listening = ready.SetResult },
                echo.stop.Token);
            echo.Port = await ready.Task.WaitAsync(Limit);
            return echo;
        }

        public async ValueTask DisposeAsync()
        {
            await stop.CancelAsync();
            await server.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
            stop.Dispose();
        }
    }

    private static async Task ExpectEchoAsync(string text, Connection connection)
    {
        await connection.SendAsync(Message.FromText(text)).WaitAsync(Limit);
        Assert.Equal(text, (await connection.ReceiveAsync().WaitAsync(Limit))?.Text);
    }

    private static async Task ExpectDropAsync(Connection connection)
    {
        var exception = await Assert.ThrowsAnyAsync<Exception>(() => connection.ReceiveAsync().WaitAsync(Limit));
        Assert.True(Connection.IsDrop(exception), exception.ToString());
    }

    /// <summary>Connects, checks that messages come back, and waits for the connection to drop.</summary>
    private async Task<Connection> ConnectAndDropAsync(Relay relay, bool blocked = false)
    {
        var connection = await new Communicator("test", "Client", clientIdentity).ConnectAsync("127.0.0.1", relay.Port);
        await connection.PairAsync(clientTrusts, (_, _) => throw new InvalidOperationException("The client was asked for a code."));
        await ExpectEchoAsync("before", connection);
        relay.Cut(blocked);
        await ExpectDropAsync(connection);
        return connection;
    }

    [Fact]
    public async Task A_dropped_connection_is_made_again_without_a_code_as_often_as_it_drops()
    {
        await using var server = await Echo.StartAsync(serverIdentity, serverTrusts);
        await using var relay = new Relay(server.Port);
        var connection = await ConnectAndDropAsync(relay);
        for (var round = 1; round <= 3; round++)
        {
            var next = await connection.ReconnectAsync(clientTrusts, Quick).WaitAsync(Limit);
            await connection.DisposeAsync();
            Assert.Equal(serverIdentity.PublicIdentity, next.Device.Identity);
            await ExpectEchoAsync($"round {round}", next);
            relay.Cut();
            await ExpectDropAsync(next);
            connection = next;
        }
        await connection.DisposeAsync();
        Assert.Equal(4, relay.Accepted);
    }

    [Fact]
    public async Task A_connection_that_keeps_dropping_uses_up_the_tries()
    {
        // The other app fails each time, so every new connection drops at once.
        var ready = new TaskCompletionSource<int>();
        using var stop = new CancellationTokenSource();
        var hosting = new Communicator("test", "Server", serverIdentity).HostAsync(
            (_, _) => throw new InvalidOperationException("The app is broken."),
            new HostOptions { Advertise = false, Listening = ready.SetResult },
            stop.Token);
        var connection = await new Communicator("test", "Client", clientIdentity).ConnectAsync("127.0.0.1", await ready.Task.WaitAsync(Limit));
        var attempts = new List<int>();
        var exception = await Assert.ThrowsAsync<ReconnectionException>(async () =>
        {
            while (true)
            {
                await ExpectDropAsync(connection);
                var dropped = connection;
                connection = await dropped.ReconnectAsync(null, Quick with { MaximumAttempts = 4 }, attempts.Add).WaitAsync(Limit);
                await dropped.DisposeAsync();
            }
        });
        Assert.Equal(ReconnectionError.KeepsDropping, exception.Error);
        Assert.Equal([1, 2, 3, 4], attempts);
        await connection.DisposeAsync();
        await stop.CancelAsync();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => hosting.WaitAsync(Limit));
    }

    [Fact]
    public async Task It_keeps_trying_until_the_device_can_be_reached()
    {
        await using var server = await Echo.StartAsync(serverIdentity, serverTrusts);
        await using var relay = new Relay(server.Port);
        await using var dropped = await ConnectAndDropAsync(relay, blocked: true);
        var attempts = new List<int>();
        await using var connection = await dropped.ReconnectAsync(clientTrusts, Quick, attempt =>
        {
            attempts.Add(attempt);
            if (attempt == 4)
            {
                relay.Blocked = false;
            }
        }).WaitAsync(Limit);
        Assert.Equal([1, 2, 3, 4], attempts);
        await ExpectEchoAsync("after", connection);
    }

    [Fact]
    public async Task It_gives_up_after_the_last_try()
    {
        await using var server = await Echo.StartAsync(serverIdentity, serverTrusts);
        await using var relay = new Relay(server.Port);
        await using var dropped = await ConnectAndDropAsync(relay, blocked: true);
        var exception = await Assert.ThrowsAnyAsync<Exception>(() => dropped.ReconnectAsync(clientTrusts, Quick with { MaximumAttempts = 3 }).WaitAsync(Limit));
        Assert.True(Connection.IsDrop(exception), exception.ToString());
        Assert.Equal(4, relay.Accepted);
    }

    [Fact]
    public async Task A_port_that_nothing_listens_on_is_tried_again()
    {
        var server = await Echo.StartAsync(serverIdentity, serverTrusts);
        var relay = new Relay(server.Port);
        await using var dropped = await ConnectAndDropAsync(relay);
        await relay.DisposeAsync();
        await server.DisposeAsync();
        var attempts = 0;
        await Assert.ThrowsAsync<SocketException>(() => dropped.ReconnectAsync(clientTrusts, Quick with { MaximumAttempts = 2 }, _ => attempts++).WaitAsync(Limit));
        Assert.Equal(2, attempts);
    }

    [Fact]
    public async Task A_device_that_stops_answering_uses_up_one_try_at_a_time()
    {
        await using var server = await Echo.StartAsync(serverIdentity, serverTrusts);
        await using var relay = new Relay(server.Port);
        await using var dropped = await ConnectAndDropAsync(relay);
        using var silent = new TcpListener(IPAddress.Loopback, 0);
        silent.Start();
        relay.Target = ((IPEndPoint)silent.LocalEndpoint).Port;
        var policy = Quick with { MaximumAttempts = 2, AttemptTimeout = TimeSpan.FromMilliseconds(200) };
        var exception = await Assert.ThrowsAsync<ProtocolException>(() => dropped.ReconnectAsync(clientTrusts, policy).WaitAsync(Limit));
        Assert.Equal(ProtocolError.HandshakeTimedOut, exception.Error);
        Assert.Equal(3, relay.Accepted);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task A_different_device_at_the_same_address_is_refused(bool pairs)
    {
        // Even one that this device trusts, because it isn't the one the user was talking to.
        var other = new DeviceIdentity();
        clientTrusts.Add(new TrustedDevice(other.PublicIdentity, "Other", DateTimeOffset.Now, null));
        await using var server = await Echo.StartAsync(serverIdentity, serverTrusts);
        await using var otherServer = await Echo.StartAsync(other, serverTrusts);
        await using var relay = new Relay(server.Port);
        await using var dropped = await ConnectAndDropAsync(relay);
        relay.Target = otherServer.Port;
        var exception = await Assert.ThrowsAsync<ReconnectionException>(() => dropped.ReconnectAsync(pairs ? clientTrusts : null, Quick).WaitAsync(Limit));
        Assert.Equal(ReconnectionError.DifferentDevice, exception.Error);
        Assert.Equal(2, relay.Accepted);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task Devices_that_no_longer_trust_each_other_are_not_paired_again_behind_the_users_back(bool byServer)
    {
        await using var server = await Echo.StartAsync(serverIdentity, serverTrusts);
        await using var relay = new Relay(server.Port);
        await using var dropped = await ConnectAndDropAsync(relay);
        var list = byServer ? serverTrusts : clientTrusts;
        list.Remove(list.All[0]);
        var exception = await Assert.ThrowsAsync<ReconnectionException>(() => dropped.ReconnectAsync(clientTrusts, Quick).WaitAsync(Limit));
        Assert.Equal(ReconnectionError.PairingNeeded, exception.Error);
        Assert.Equal(2, relay.Accepted);
        // Nobody asked for a code, so the server must not show one.
        await Task.Delay(300);
        Assert.Equal(0, server.CodeChanges);
        Assert.Empty(list.All);
    }

    [Fact]
    public async Task Only_the_device_that_made_a_connection_can_make_it_again()
    {
        var outcome = new TaskCompletionSource<Exception?>();
        using var stop = new CancellationTokenSource();
        var ready = new TaskCompletionSource<int>();
        var publishing = new Communicator("test", "Server").HostAsync(
            async (connection, cancellationToken) => outcome.SetResult(await Record.ExceptionAsync(() => connection.ReconnectAsync(null, cancellationToken: cancellationToken))),
            new HostOptions { Advertise = false, Listening = ready.SetResult },
            stop.Token);
        await using (await new Communicator("test", "Client").ConnectAsync("127.0.0.1", await ready.Task.WaitAsync(Limit)))
        {
            Assert.Equal(ReconnectionError.NotPossible, Assert.IsType<ReconnectionException>(await outcome.Task.WaitAsync(Limit)).Error);
        }
        await stop.CancelAsync();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => publishing.WaitAsync(Limit));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task Cancelling_stops_it_during_a_wait_and_during_a_try(bool whileWaiting)
    {
        await using var server = await Echo.StartAsync(serverIdentity, serverTrusts);
        await using var relay = new Relay(server.Port);
        await using var dropped = await ConnectAndDropAsync(relay, blocked: whileWaiting);
        using var silent = new TcpListener(IPAddress.Loopback, 0);
        silent.Start();
        relay.Target = ((IPEndPoint)silent.LocalEndpoint).Port;
        using var cancel = new CancellationTokenSource();
        var attempts = 0;
        var reconnecting = dropped.ReconnectAsync(clientTrusts, new ReconnectionPolicy { AttemptTimeout = TimeSpan.FromSeconds(30) }, _ => attempts++, cancel.Token);
        await Task.Delay(300);
        var before = attempts;
        var time = Stopwatch.StartNew();
        await cancel.CancelAsync();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => reconnecting.WaitAsync(Limit));
        Assert.True(time.Elapsed < TimeSpan.FromSeconds(3));
        Assert.Equal(before, attempts);
    }

    [Fact]
    public void The_waits_between_tries_grow_to_the_maximum()
    {
        var policy = new ReconnectionPolicy();
        Assert.Equal([0, 1, 2, 4, 8, 15, 15, 15], Enumerable.Range(1, 8).Select(attempt => policy.DelayBeforeAttempt(attempt).TotalSeconds));
        Assert.Equal(15, policy.DelayBeforeAttempt(int.MaxValue).TotalSeconds);
        Assert.False(Connection.IsDrop(new OperationCanceledException()));
        Assert.False(Connection.IsDrop(new FileNotFoundException()));
        Assert.False(Connection.IsDrop(new ProtocolException(ProtocolError.DecryptionFailed)));
        Assert.True(Connection.IsDrop(new IOException("", new SocketException())));
    }
}
