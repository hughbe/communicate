using System.Diagnostics;
using static Communicate.Tests.TestSupport;

namespace Communicate.Tests;

/// <summary>
/// Cancels operations at the moment they start to wait for the network. On Windows .NET then
/// sometimes reports that the operation was aborted, and not that it was cancelled.
/// </summary>
public class CancellationTests
{
    /// <summary>How long each test keeps trying. The right moment lasts for a few microseconds.</summary>
    private static readonly TimeSpan Duration = TimeSpan.FromSeconds(4);

    [Fact]
    public Task Publishing_that_is_cancelled_as_it_starts_to_listen_says_so() => RepeatAsync(async (race, token) =>
    {
        var communicator = new Communicator("test", "Host");
        await communicator.PublishAsync(EchoAsync, new PublishOptions { Advertise = false, Listening = _ => race.Start() }, token);
    });

    [Fact]
    public async Task Receiving_that_is_cancelled_as_it_starts_says_so()
    {
        var (port, stop, _) = await StartServerAsync(EchoAsync);
        await RepeatAsync(async (race, token) =>
        {
            await using var connection = await Connection.ConnectAsync("127.0.0.1", port, cancellationToken: CancellationToken.None);
            race.Start();
            await connection.ReceiveAsync(cancellationToken: token);
        });
        await stop.CancelAsync();
    }

    [Fact]
    public async Task Connecting_that_is_cancelled_says_so()
    {
        var (port, stop, _) = await StartServerAsync(EchoAsync);
        await RepeatAsync(async (race, token) =>
        {
            race.Start();
            // It can also finish before it is cancelled.
            await using var connection = await Connection.ConnectAsync("127.0.0.1", port, cancellationToken: token);
            token.WaitHandle.WaitOne();
            token.ThrowIfCancellationRequested();
        });
        await stop.CancelAsync();
    }

    /// <summary>Runs an operation again and again, each time cancelling it a little later after it starts.</summary>
    private static async Task RepeatAsync(Func<Race, CancellationToken, Task> operation)
    {
        var watch = Stopwatch.StartNew();
        for (var round = 0; watch.Elapsed < Duration; round++)
        {
            using var stop = new CancellationTokenSource();
            using var race = new Race(stop, spins: round % 200 * 5);
            var exception = await Record.ExceptionAsync(() => operation(race, stop.Token).WaitAsync(TimeSpan.FromSeconds(20)));
            await race.Finished;
            Assert.True(exception is OperationCanceledException, $"Round {round}: {exception?.ToString() ?? "no exception"}");
        }
    }

    /// <summary>Cancels a token from another thread, a set time after it is told to start.</summary>
    private sealed class Race : IDisposable
    {
        private readonly ManualResetEventSlim started = new();

        public Race(CancellationTokenSource stop, int spins) => Finished = Task.Factory.StartNew(
            () =>
            {
                started.Wait();
                Thread.SpinWait(spins);
                stop.Cancel();
            },
            CancellationToken.None,
            TaskCreationOptions.LongRunning,
            TaskScheduler.Default);

        public Task Finished { get; }

        public void Start() => started.Set();

        public void Dispose() => started.Dispose();
    }
}
