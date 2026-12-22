using System.Buffers.Binary;
using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using static Communicate.Tests.TestSupport;

namespace Communicate.Tests;

/// <summary>Checks that connections behave when the other device misbehaves or stalls.</summary>
public class RobustnessTests
{
    [Fact]
    public void The_default_size_limit_is_the_largest_array() =>
        Assert.Equal(MessageAssembler.DefaultMaximumContentLength, Array.MaxLength);

    [Fact]
    public void Headers_alone_use_little_memory()
    {
        var assembler = new MessageAssembler();
        var before = GC.GetTotalAllocatedBytes(precise: true);
        for (var id = 0u; id < 100; id++)
        {
            var header = $$"""{"contentType":"public.data","id":{{id}},"length":1000000000}""";
            assembler.Add(FrameType.Header, System.Text.Encoding.UTF8.GetBytes(header), out _);
        }
        Assert.True(GC.GetTotalAllocatedBytes(precise: true) - before < 200L << 20);
    }

    [Fact]
    public async Task Finishing_returns_on_time_when_the_other_side_has_stopped_reading()
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        var accepting = listener.AcceptSocketAsync();
        await using var connection = await Connection.ConnectAsync("127.0.0.1", ((IPEndPoint)listener.LocalEndpoint).Port);
        using var stalled = await accepting;

        // Far more than the TCP buffers hold, so sending blocks.
        var sending = connection.SendAsync(Message.FromBytes(new byte[64 << 20]));
        await Task.Delay(500);
        var watch = Stopwatch.StartNew();
        await connection.FinishAsync(TimeSpan.FromSeconds(1));
        Assert.True(watch.Elapsed < TimeSpan.FromSeconds(5));
        stalled.Close();
        await Assert.ThrowsAnyAsync<Exception>(() => sending);
    }

    [Fact]
    public async Task Sending_after_closing_throws_instead_of_losing_the_message()
    {
        var (port, stop, _) = await StartServerAsync(EchoAsync);
        await using var connection = await Connection.ConnectAsync("127.0.0.1", port);
        await connection.CloseAsync();
        await Assert.ThrowsAsync<InvalidOperationException>(() => connection.SendAsync(Message.FromText("Too late")));
        await stop.CancelAsync();
    }

    [Fact]
    public async Task Cancelling_a_send_partway_through_a_frame_closes_the_connection()
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        var accepting = listener.AcceptSocketAsync();
        await using var connection = await Connection.ConnectAsync("127.0.0.1", ((IPEndPoint)listener.LocalEndpoint).Port);
        using var socket = await accepting;

        using var cancellation = new CancellationTokenSource(TimeSpan.FromMilliseconds(500));
        await Assert.ThrowsAnyAsync<OperationCanceledException>(
            () => connection.SendAsync(Message.FromBytes(new byte[64 << 20]), cancellation.Token));

        // Every whole frame that was written is intact, and nothing follows the broken one.
        var sent = new List<byte>();
        var buffer = new byte[1 << 20];
        try
        {
            int count;
            while ((count = await socket.ReceiveAsync(buffer).WaitAsync(TimeSpan.FromSeconds(10))) > 0)
            {
                sent.AddRange(buffer.AsSpan(0, count));
            }
        }
        catch (SocketException)
        {
        }
        var bytes = sent.ToArray();
        for (var offset = 0; offset + WireProtocol.FramePrefixLength <= bytes.Length;)
        {
            Assert.InRange(bytes[offset], (byte)1, (byte)3);
            offset += WireProtocol.FramePrefixLength + (int)BinaryPrimitives.ReadUInt32BigEndian(bytes.AsSpan(offset + 1));
        }
        await Assert.ThrowsAnyAsync<Exception>(() => connection.SendAsync(Message.FromText("More")));
    }

    [Fact]
    public async Task A_connection_refuses_messages_larger_than_its_limit()
    {
        var (port, stop, _) = await StartServerAsync(async (connection, token) =>
        {
            await connection.SendAsync(Message.FromBytes(new byte[1000]), token);
            await connection.SendAsync(Message.FromBytes(new byte[1001]), token);
        });
        await using var connection = await Connection.ConnectAsync("127.0.0.1", port, maximumMessageSize: 1000);
        Assert.Equal(1000, (await connection.ReceiveAsync())?.Content.Length);
        var exception = await Assert.ThrowsAsync<ProtocolException>(() => connection.ReceiveAsync());
        Assert.Equal(ProtocolError.MessageTooLarge, exception.Error);
        await stop.CancelAsync();
    }
}
