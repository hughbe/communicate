using System.Collections.Concurrent;
using System.Diagnostics;
using Xunit.Abstractions;

namespace Communicate.Tests;

/// <summary>A test that needs the Bonjour functions in Windows 10 and later, and is skipped elsewhere.</summary>
[AttributeUsage(AttributeTargets.Method)]
public sealed class WindowsFactAttribute : FactAttribute
{
    public WindowsFactAttribute()
    {
        if (!OperatingSystem.IsWindowsVersionAtLeast(10))
        {
            Skip = "Discovery needs Windows 10 or later.";
        }
    }
}

/// <summary>
/// Advertises communicators with Bonjour and finds them again on the same computer. This runs the
/// real Windows functions, but doesn't show that two computers can find each other.
/// </summary>
public sealed class DiscoveryTests(ITestOutputHelper output)
{
    private static readonly TimeSpan Limit = TimeSpan.FromSeconds(30);

    /// <summary>A service type that nothing else on the network uses.</summary>
    private readonly ServiceType serviceType = new($"ct-{Guid.NewGuid().ToString("N")[..8]}");

    [WindowsFact]
    public async Task A_published_device_is_found_connected_to_and_removed()
    {
        // Windows would split the advertised name at the dot.
        const string Name = "Studio PC No. 1";
        using var search = new Search(new Communicator(serviceType, "Browser"), output);
        await using var device = await Device.StartAsync(new Communicator(serviceType, Name), output, new() { ["room"] = "Küche", ["empty"] = "" });

        var peers = await search.WaitForAsync(peers => peers.Count > 0);

        var peer = Assert.Single(peers);
        Assert.Equal("Studio PC No- 1", peer.Name);
        Assert.Equal(device.Port, peer.Port);
        Assert.Equal(serviceType, peer.ServiceType);
        Assert.EndsWith(".local", peer.HostName, StringComparison.OrdinalIgnoreCase);
        Assert.Equal("Küche", peer.TxtRecord["room"]);
        Assert.Equal("", peer.TxtRecord["empty"]);

        await using (var connection = await new Communicator(serviceType, "Client").ConnectAsync(peer).WaitAsync(Limit))
        {
            Assert.Equal(Name, connection.Peer.Name);
            await connection.SendAsync(Message.FromText("Hello"));
            Assert.Equal("Hello", (await connection.ReceiveAsync().WaitAsync(Limit))?.Text);
            await connection.CloseAsync();
            Assert.Null(await connection.ReceiveAsync().WaitAsync(Limit));
            await connection.FinishAsync();
        }

        await device.DisposeAsync();
        await search.WaitForAsync(peers => peers.Count == 0);
    }

    [WindowsFact]
    public async Task Apple_devices_are_found_whatever_their_names()
    {
        // Windows' own lookup by name fails for the last three.
        string[] names = ["Mac", "Hugh’s MacBook Air 🎹", "Mac No. 1", "Élodie’s iPhone", "Back\\slash \\032"];
        await using var device = await Device.StartAsync(new Communicator(serviceType, "Real"), output, advertise: false);
        using var devices = new FakeAppleDevices(serviceType, names, device.Port);
        using var search = new Search(new Communicator(serviceType, "Browser"), output);

        var peers = await search.WaitForAsync(peers => peers.Count == names.Length);

        Assert.Equal(names.Order(StringComparer.Ordinal), peers.Select(peer => peer.Name).Order(StringComparer.Ordinal));
        foreach (var peer in peers)
        {
            Assert.Equal(device.Port, peer.Port);
            Assert.StartsWith("Fake-Device-", peer.HostName, StringComparison.Ordinal);
            Assert.NotEmpty(peer.Addresses);
            Assert.Equal("Küche", peer.TxtRecord["room"]);
            Assert.Equal("", peer.TxtRecord["flag"]);
        }
        await using var connection = await new Communicator(serviceType, "Client").ConnectAsync(peers[0]).WaitAsync(Limit);
        Assert.Equal("Real", connection.Peer.Name);
    }

    [WindowsFact]
    public async Task Devices_that_send_only_their_names_first_are_looked_up()
    {
        using var devices = new FakeAppleDevices(serviceType, ["Mac"], 50999, sendsEverything: false);
        using var search = new Search(new Communicator(serviceType, "Browser"), output);

        var peer = Assert.Single(await search.WaitForAsync(peers => peers.Count > 0));

        Assert.Equal("Mac", peer.Name);
        Assert.Equal(50999, peer.Port);
        Assert.Equal("Küche", peer.TxtRecord["room"]);
    }

    [WindowsFact]
    public async Task Names_outside_ASCII_can_be_published()
    {
        await using var device = await Device.StartAsync(new Communicator(serviceType, "Zoë’s PC 🎹"), output);
        using var search = new Search(new Communicator(serviceType, "Browser"), output);

        var peer = Assert.Single(await search.WaitForAsync(peers => peers.Count > 0));

        // Windows advertises these names in lower case.
        Assert.Equal("Zoë’s PC 🎹", peer.Name, ignoreCase: true);
        await using var connection = await new Communicator(serviceType, "Client").ConnectAsync(peer).WaitAsync(Limit);
        Assert.Equal("Zoë’s PC 🎹", connection.Peer.Name);
    }

    [WindowsFact]
    public async Task A_search_finds_devices_that_were_published_before_it_started()
    {
        await using var second = await Device.StartAsync(new Communicator(serviceType, "Second"), output);
        await using var first = await Device.StartAsync(new Communicator(serviceType, "First"), output);
        using var search = new Search(new Communicator(serviceType, "Browser"), output);

        var peers = await search.WaitForAsync(peers => peers.Count == 2);

        Assert.Equal(["First", "Second"], peers.Select(peer => peer.Name));
        Assert.Equal([first.Port, second.Port], peers.Select(peer => peer.Port));
    }

    /// <summary>Windows calls back on its own threads, so freeing memory too early would crash the test process.</summary>
    [WindowsFact]
    public async Task Searching_and_publishing_can_start_and_stop_repeatedly()
    {
        for (var round = 0; round < 10; round++)
        {
            using var search = new Search(new Communicator(serviceType, "Browser"), output);
            await using var device = await Device.StartAsync(new Communicator(serviceType, $"Round {round}"), output);
            if (round % 2 == 0)
            {
                await search.WaitForAsync(peers => peers.Any(peer => peer.Name == $"Round {round}"));
            }
        }
    }

    /// <summary>A communicator that is advertised and echoes messages until it is disposed.</summary>
    private sealed class Device : IAsyncDisposable
    {
        private readonly CancellationTokenSource stop = new();
        private Task publishing = Task.CompletedTask;

        public int Port { get; private set; }

        public static async Task<Device> StartAsync(Communicator communicator, ITestOutputHelper output, Dictionary<string, string>? txtRecord = null, bool advertise = true)
        {
            var device = new Device();
            var ready = new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);
            var watch = Stopwatch.StartNew();
            device.publishing = communicator.PublishAsync(
                TestSupport.EchoAsync,
                new PublishOptions { Advertise = advertise, TxtRecord = txtRecord, Listening = ready.SetResult },
                device.stop.Token);
            await (await Task.WhenAny(ready.Task, device.publishing).WaitAsync(Limit));
            device.Port = await ready.Task;
            output.WriteLine($"Published {communicator.Name} on port {device.Port} after {watch.ElapsedMilliseconds} ms");
            return device;
        }

        public async ValueTask DisposeAsync()
        {
            await stop.CancelAsync();
            await Assert.ThrowsAnyAsync<OperationCanceledException>(() => publishing.WaitAsync(Limit));
        }
    }

    /// <summary>Collects the lists that a search yields until it is disposed.</summary>
    private sealed class Search : IDisposable
    {
        private readonly CancellationTokenSource stop = new();
        private readonly BlockingCollection<IReadOnlyList<Peer>> updates = [];
        private readonly Stopwatch watch = Stopwatch.StartNew();

        public Search(Communicator communicator, ITestOutputHelper output) => _ = Task.Run(async () =>
        {
            try
            {
                await foreach (var peers in communicator.BrowseAsync(stop.Token))
                {
                    output.WriteLine($"{watch.ElapsedMilliseconds} ms: [{string.Join("; ", peers.Select(peer => $"{peer.Name} at {peer.HostName}:{peer.Port} [{string.Join(", ", peer.Addresses)}]"))}]");
                    updates.Add(peers);
                }
            }
            catch (Exception exception) when (exception is not OperationCanceledException)
            {
                output.WriteLine($"The search failed: {exception}");
            }
            catch (OperationCanceledException)
            {
            }
        });

        public Task<IReadOnlyList<Peer>> WaitForAsync(Func<IReadOnlyList<Peer>, bool> condition) => Task.Run(() =>
        {
            using var limit = new CancellationTokenSource(Limit);
            while (true)
            {
                try
                {
                    var peers = updates.Take(limit.Token);
                    if (condition(peers))
                    {
                        return peers;
                    }
                }
                catch (OperationCanceledException)
                {
                    throw new TimeoutException("The search didn't find what the test expected.");
                }
            }
        });

        public void Dispose() => stop.Cancel();
    }
}
