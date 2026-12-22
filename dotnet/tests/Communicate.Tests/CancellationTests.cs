using System.Diagnostics;
using System.Net.Sockets;
using static Communicate.Tests.TestSupport;

namespace Communicate.Tests;

/// <summary>
/// On Windows, an operation that is cancelled at the moment it starts to wait for the network is
/// sometimes reported as aborted, and not as cancelled.
/// </summary>
public class CancellationTests
{
    /// <summary>Cancels a little later each time, because the right moment lasts for a few microseconds.</summary>
    [Fact]
    public async Task Publishing_that_is_cancelled_as_it_starts_to_listen_says_so()
    {
        var communicator = new Communicator("test", "Host");
        var watch = Stopwatch.StartNew();
        for (var round = 0; watch.Elapsed < TimeSpan.FromSeconds(4); round++)
        {
            using var stop = new CancellationTokenSource();
            using var listening = new ManualResetEventSlim();
            var spins = round % 200 * 5;
            var cancelling = Task.Factory.StartNew(
                () =>
                {
                    listening.Wait();
                    Thread.SpinWait(spins);
                    stop.Cancel();
                },
                CancellationToken.None,
                TaskCreationOptions.LongRunning,
                TaskScheduler.Default);

            var options = new PublishOptions { Advertise = false, Listening = _ => listening.Set() };
            var exception = await Record.ExceptionAsync(() => communicator.PublishAsync(EchoAsync, options, stop.Token).WaitAsync(TimeSpan.FromSeconds(20)));
            await cancelling;
            Assert.True(exception is OperationCanceledException, $"Round {round}: {exception?.ToString() ?? "no exception"}");
        }
    }

    [Theory]
    [InlineData(SocketError.OperationAborted, true, true)]
    [InlineData(SocketError.OperationAborted, false, false)]
    [InlineData(SocketError.ConnectionReset, true, false)]
    public async Task Only_operations_that_were_cancelled_are_reported_as_cancelled(SocketError error, bool cancelled, bool reported)
    {
        using var stop = new CancellationTokenSource();
        if (cancelled)
        {
            await stop.CancelAsync();
        }
        // Sockets throw the first of these, and streams the second.
        var aborted = new SocketException((int)error);
        foreach (var exception in new Exception[] { aborted, new IOException("Aborted", aborted) })
        {
            Exception?[] thrown =
            [
                await Record.ExceptionAsync(async () => await ValueTask.FromException(exception).ReportCancellationAsync(stop.Token)),
                await Record.ExceptionAsync(async () => await ValueTask.FromException<int>(exception).ReportCancellationAsync(stop.Token)),
            ];
            Assert.All(thrown, actual =>
            {
                if (reported)
                {
                    Assert.Equal(stop.Token, Assert.IsType<OperationCanceledException>(actual).CancellationToken);
                }
                else
                {
                    Assert.Same(exception, actual);
                }
            });
        }
    }
}
