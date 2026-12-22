using System.Diagnostics;
using static Communicate.Tests.TestSupport;

namespace Communicate.Tests;

/// <summary>Checks that connections behave when the other device misbehaves or stalls.</summary>
public class RobustnessTests
{
    [Fact]
    public void Messages_over_256_MB_are_refused_unless_the_app_allows_them()
    {
        static byte[] Header(long length) => System.Text.Encoding.UTF8.GetBytes($$"""{"contentType":"public.data","id":1,"length":{{length}}}""");
        new MessageAssembler().Add(FrameType.Header, Header(256 << 20), out _);
        var error = Assert.Throws<ProtocolException>(() => new MessageAssembler().Add(FrameType.Header, Header((256 << 20) + 1), out _));
        Assert.Equal(ProtocolError.MessageTooLarge, error.Error);
        new MessageAssembler { MaximumContentLength = 1L << 40 }.Add(FrameType.Header, Header(Array.MaxLength), out _);
    }

    [Fact]
    public void Headers_alone_use_little_memory()
    {
        var assembler = new MessageAssembler();
        var before = GC.GetTotalAllocatedBytes(precise: true);
        for (var id = 0u; id < 100; id++)
        {
            var header = $$"""{"contentType":"public.data","id":{{id}},"length":200000000}""";
            assembler.Add(FrameType.Header, System.Text.Encoding.UTF8.GetBytes(header), out _);
        }
        Assert.True(GC.GetTotalAllocatedBytes(precise: true) - before < 200L << 20);
    }

    [Fact]
    public async Task Finishing_returns_on_time_when_the_other_side_has_stopped_reading()
    {
        var (connection, stalled) = await ConnectPairAsync();

        // Far more than the TCP buffers hold, so sending blocks.
        var sending = connection.SendAsync(Message.FromBytes(new byte[64 << 20]));
        await Task.Delay(500);
        var watch = Stopwatch.StartNew();
        Assert.False(await connection.FinishAsync(TimeSpan.FromSeconds(1)));
        Assert.True(watch.Elapsed < TimeSpan.FromSeconds(5));
        await stalled.DisposeAsync();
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
        var (connection, other) = await ConnectPairAsync();
        await connection.SendAsync(Message.FromText("before"));
        using var cancellation = new CancellationTokenSource(TimeSpan.FromMilliseconds(500));
        await Assert.ThrowsAnyAsync<OperationCanceledException>(
            () => connection.SendAsync(Message.FromBytes(new byte[64 << 20]), cancellation.Token));

        // What was sent before is intact, and nothing follows the message that was cut off.
        Assert.Equal("before", (await other.ReceiveAsync())?.Text);
        await Assert.ThrowsAnyAsync<Exception>(() => other.ReceiveAsync().WaitAsync(TimeSpan.FromSeconds(10)));
        await other.DisposeAsync();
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
