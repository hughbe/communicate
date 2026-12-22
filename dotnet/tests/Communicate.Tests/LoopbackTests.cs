using System.Collections.Concurrent;
using static Communicate.Tests.TestSupport;

namespace Communicate.Tests;

/// <summary>Sends messages over real TCP connections on this machine.</summary>
public class LoopbackTests
{
    [Fact]
    public async Task Messages_sent_to_a_server_come_back_intact_and_the_peer_name_is_known()
    {
        var (port, stop, server) = await StartServerAsync(EchoAsync, "Echo");
        await using var connection = await Connection.ConnectAsync("127.0.0.1", port, "Client");

        var large = Enumerable.Range(0, 1_000_000).Select(index => (byte)index).ToArray();
        Message[] sent = [Message.FromText("Hello"), Message.FromBytes(large, "large.bin"), Message.FromJson(new { a = 1 })];

        // Receive while sending, so neither side blocks on a full TCP buffer.
        var progress = new ConcurrentQueue<double>();
        var receiving = Task.Run(async () =>
        {
            var received = new List<Message>();
            foreach (var _ in sent)
            {
                received.Add((await connection.ReceiveAsync(new SynchronousProgress(progress.Enqueue)))!);
            }
            return received;
        });
        foreach (var message in sent)
        {
            await connection.SendAsync(message);
        }
        var received = await receiving;

        Assert.Equal(sent.Select(message => message.Content.ToArray()), received.Select(message => message.Content.ToArray()));
        Assert.Equal(sent.Select(message => message.Name), received.Select(message => message.Name));
        Assert.All(received, message => Assert.Equal("true", message.Metadata["echo"]));
        // Each message's progress starts at 0 and ends at 1.
        Assert.Equal(sent.Length, progress.Count(fraction => fraction == 1));
        Assert.True(progress.Count > 2 * sent.Length);
        Assert.Equal("Echo", connection.Device.Name);

        await connection.CloseAsync();
        Assert.Null(await connection.ReceiveAsync());
        Assert.True(await connection.FinishAsync());
        await stop.CancelAsync();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => server);
    }

    [Fact]
    public async Task Messages_sent_from_several_threads_at_once_all_arrive()
    {
        var (port, stop, _) = await StartServerAsync(EchoAsync);
        await using var connection = await Connection.ConnectAsync("127.0.0.1", port);

        var receiving = Task.Run(async () =>
        {
            var names = new HashSet<string>();
            for (var count = 0; count < 20; count++)
            {
                var message = (await connection.ReceiveAsync())!;
                Assert.Equal(300_000 + int.Parse(message.Name!, System.Globalization.CultureInfo.InvariantCulture), message.Content.Length);
                names.Add(message.Name!);
            }
            return names;
        });
        await Task.WhenAll(Enumerable.Range(0, 20).Select(index =>
            Task.Run(() => connection.SendAsync(Message.FromBytes(Enumerable.Repeat((byte)index, 300_000 + index).ToArray(), $"{index}")))));
        Assert.Equal(20, (await receiving).Count);
        await connection.CloseAsync();
        await stop.CancelAsync();
    }

    [Fact]
    public async Task ReceiveAsync_returns_null_after_the_other_side_says_goodbye()
    {
        var (port, stop, _) = await StartServerAsync(async (connection, cancellationToken) =>
        {
            await connection.SendAsync(Message.FromText("bye"), cancellationToken);
        });
        await using var connection = await Connection.ConnectAsync("127.0.0.1", port);
        Assert.Equal("bye", (await connection.ReceiveAsync())?.Text);
        Assert.Null(await connection.ReceiveAsync());
        Assert.Null(await connection.ReceiveAsync());
        await stop.CancelAsync();
    }

    [Fact]
    public async Task A_server_that_speaks_another_version_is_rejected()
    {
        using var stop = new CancellationTokenSource();
        var (port, _) = StartRawServer(async socket =>
        {
            await socket.SendAsync(Frame(1, """{"protocolName":"communicate","version":99}"""));
            await Task.Delay(Timeout.Infinite, stop.Token);
        });
        var error = await Assert.ThrowsAsync<ProtocolException>(() => Connection.ConnectAsync("127.0.0.1", port));
        Assert.Equal((ProtocolError.UnsupportedVersion, 99L), (error.Error, error.Value));
        await stop.CancelAsync();
    }

    [Fact]
    public async Task A_stream_that_ends_without_a_goodbye_is_an_error()
    {
        // During the handshake.
        var (port, _) = StartRawServer(socket => socket.SendAsync(Frame(1, """{"protocolName":"communicate","version":1}""")));
        var error = await Assert.ThrowsAnyAsync<Exception>(() => Connection.ConnectAsync("127.0.0.1", port));
        Assert.True(error is IOException or ProtocolException { Error: ProtocolError.EndedWithoutGoodbye });

        // After a message.
        var (client, server) = await ConnectPairAsync();
        await server.SendAsync(Message.FromText("cut off"));
        await server.DisposeAsync();
        Assert.Equal("cut off", (await client.ReceiveAsync())?.Text);
        var ended = await Assert.ThrowsAsync<ProtocolException>(() => client.ReceiveAsync());
        Assert.Equal(ProtocolError.EndedWithoutGoodbye, ended.Error);
        await client.DisposeAsync();
    }

    [Fact]
    public async Task A_handler_that_throws_ends_only_its_own_connection_and_the_app_is_told()
    {
        var failures = new BlockingCollection<(RemoteDevice? Device, Exception Exception)>();
        using var stop = new CancellationTokenSource();
        var ready = new TaskCompletionSource<int>();
        var hosting = new Communicator("test", "Server").HostAsync(async (connection, cancellationToken) =>
        {
            var message = await connection.ReceiveAsync(cancellationToken: cancellationToken);
            if (message?.Text == "fail")
            {
                throw new InvalidOperationException("Handler failed.");
            }
            await connection.SendAsync(message!, cancellationToken);
        }, new HostOptions { Advertise = false, Listening = ready.SetResult, ConnectionFailed = (device, exception) => failures.Add((device, exception)) }, stop.Token);
        var port = await ready.Task;

        await using (var failing = await Connection.ConnectAsync("127.0.0.1", port, "Phone"))
        {
            await failing.SendAsync(Message.FromText("fail"));
            Assert.False(await failing.FinishAsync());
        }
        Assert.True(failures.TryTake(out var failure, TimeSpan.FromSeconds(10)));
        Assert.Equal(("Phone", "Handler failed."), (failure.Device?.Name, failure.Exception.Message));

        // Something that isn't a communicator.
        using (var stranger = new System.Net.Sockets.TcpClient("127.0.0.1", port))
        {
            await stranger.GetStream().WriteAsync("GET / HTTP/1.1\r\n\r\n"u8.ToArray());
            Assert.True(failures.TryTake(out failure, TimeSpan.FromSeconds(10)));
            Assert.Null(failure.Device);
        }

        await using var working = await Connection.ConnectAsync("127.0.0.1", port);
        await working.SendAsync(Message.FromText("ok"));
        Assert.Equal("ok", (await working.ReceiveAsync())?.Text);
        Assert.True(await working.FinishAsync());

        // Stopping isn't a failure.
        await using var waiting = await Connection.ConnectAsync("127.0.0.1", port);
        await stop.CancelAsync();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => hosting);
        Assert.Empty(failures);
    }

    [Fact]
    public async Task Messages_arrive_after_this_side_has_said_goodbye()
    {
        var large = new byte[600_000];
        var (port, stop, _) = await StartServerAsync(async (connection, cancellationToken) =>
        {
            await connection.ReceiveAsync(cancellationToken: cancellationToken);
            await Task.Delay(300, cancellationToken);
            await connection.SendAsync(Message.FromBytes(large), cancellationToken);
        });
        await using var connection = await Connection.ConnectAsync("127.0.0.1", port);
        var receiving = connection.ReceiveAsync();
        await connection.SendAsync(Message.FromText("go"));
        await connection.CloseAsync();
        Assert.Equal(large.Length, (await receiving)?.Content.Length);
        Assert.Null(await connection.ReceiveAsync());
        await stop.CancelAsync();
    }

    /// <summary>Reports progress on the calling thread, unlike <see cref="Progress{T}"/>.</summary>
    private sealed class SynchronousProgress(Action<double> report) : IProgress<Transfer>
    {
        public void Report(Transfer value) => report(value.FractionCompleted);
    }
}
