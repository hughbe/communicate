using System.Text;

namespace Communicate.Tests;

public class PairingTests
{
    private static readonly TimeSpan Limit = TimeSpan.FromSeconds(20);

    /// <summary>A server that lets paired devices in and greets them.</summary>
    private sealed class Host : IAsyncDisposable
    {
        private readonly CancellationTokenSource stop = new();
        private Task server = Task.CompletedTask;

        private Host(TrustedDevices devices, TimeSpan? codeLifetime)
        {
            Devices = devices;
            Pairing = new PairingHost(devices) { CodeLifetime = codeLifetime ?? TimeSpan.FromMinutes(5) };
        }

        public TrustedDevices Devices { get; }

        public PairingHost Pairing { get; }

        public int Port { get; private set; }

        /// <summary>The exception that ended each connection, or null if the device was let in.</summary>
        public System.Collections.Concurrent.BlockingCollection<Exception?> Outcomes { get; } = [];

        public static async Task<Host> StartAsync(DeviceIdentity? identity = null, TrustedDevices? devices = null, TimeSpan? codeLifetime = null)
        {
            var host = new Host(devices ?? new TrustedDevices(), codeLifetime);
            var ready = new TaskCompletionSource<int>();
            host.server = new Communicator("test", "Host", identity).HostAsync(
                async (connection, cancellationToken) =>
                {
                    try
                    {
                        await host.Pairing.AdmitAsync(connection, cancellationToken);
                    }
                    catch (Exception exception)
                    {
                        host.Outcomes.Add(exception, CancellationToken.None);
                        throw;
                    }
                    host.Outcomes.Add(null, CancellationToken.None);
                    await connection.SendAsync(Message.FromText("Welcome"), cancellationToken);
                    await foreach (var _ in connection.ReceiveAllAsync(cancellationToken))
                    {
                    }
                },
                new HostOptions { Advertise = false, Listening = ready.SetResult },
                host.stop.Token);
            host.Port = await ready.Task.WaitAsync(Limit);
            return host;
        }

        /// <summary>The code of the oldest request, once there is one.</summary>
        public async Task<string> CodeAsync()
        {
            await WaitUntilAsync(() => Pairing.Requests.Count > 0);
            return Pairing.Requests[0].Code;
        }

        public async ValueTask DisposeAsync()
        {
            await stop.CancelAsync();
            await server.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
            stop.Dispose();
            Outcomes.Dispose();
        }
    }

    /// <summary>A device that connects to the host.</summary>
    private sealed class Client(DeviceIdentity? identity = null, TrustedDevices? devices = null)
    {
        public DeviceIdentity Identity { get; } = identity ?? new DeviceIdentity();

        public TrustedDevices Devices { get; } = devices ?? new TrustedDevices();

        public List<CodeRequest> Requests { get; } = [];

        public Task<Connection> ConnectAsync(int port, string name = "Client") =>
            new Communicator("test", name, Identity).ConnectAsync("127.0.0.1", port);

        /// <summary>Connects and pairs, and returns the greeting.</summary>
        public async Task<string?> PairAsync(int port, Func<int, CancellationToken, Task<string>> code, string name = "Client")
        {
            await using var connection = await ConnectAsync(port, name);
            await connection.PairAsync(Devices, (request, cancellationToken) =>
            {
                Requests.Add(request);
                return code(Requests.Count - 1, cancellationToken);
            }).WaitAsync(Limit);
            var greeting = await connection.ReceiveAsync().WaitAsync(Limit);
            await connection.FinishAsync();
            return greeting?.Text;
        }
    }

    private static async Task WaitUntilAsync(Func<bool> condition)
    {
        var deadline = DateTime.UtcNow + Limit;
        while (!condition())
        {
            Assert.True(DateTime.UtcNow < deadline, "It didn't happen in time.");
            await Task.Delay(5);
        }
    }

    private static string Wrong(string code) => code == "000000" ? "111111" : "000000";

    private static async Task<string> NeverAsync(CancellationToken cancellationToken)
    {
        await Task.Delay(Timeout.Infinite, cancellationToken);
        return "";
    }

    private static async Task AssertFailsAsync(PairingError error, Func<Task> action) =>
        Assert.Equal(error, (await Assert.ThrowsAsync<PairingException>(action)).Error);

    private static void AssertOutcome(PairingError error, Host host)
    {
        Assert.True(host.Outcomes.TryTake(out var outcome, Limit));
        Assert.Equal(error, Assert.IsType<PairingException>(outcome).Error);
    }

    // Pairing

    [Fact]
    public async Task The_right_code_pairs_both_devices_and_they_dont_need_one_next_time()
    {
        await using var host = await Host.StartAsync();
        var client = new Client();
        Assert.Equal("Welcome", await client.PairAsync(host.Port, (_, _) => host.CodeAsync(), "Kitchen\nPC"));
        Assert.Empty(host.Pairing.Requests);
        var saved = Assert.Single(host.Devices.All);
        Assert.Equal((client.Identity.PublicIdentity, "Kitchen PC"), (saved.Identity, saved.Name));
        Assert.Equal("Host", Assert.Single(client.Devices.All).Name);

        Assert.Equal("Welcome", await client.PairAsync(host.Port, (_, _) => Task.FromResult(""), "New Name"));
        Assert.Single(client.Requests);
        Assert.Equal("New Name", Assert.Single(host.Devices.All).Name);
    }

    [Fact]
    public async Task After_pairing_once_either_device_can_connect_to_the_other_without_a_code()
    {
        var identity = new DeviceIdentity();
        await using var host = await Host.StartAsync(identity);
        var client = new Client();
        await client.PairAsync(host.Port, (_, _) => host.CodeAsync());

        await using var formerClient = await Host.StartAsync(client.Identity, client.Devices);
        var formerHost = new Client(identity, host.Devices);
        Assert.Equal("Welcome", await formerHost.PairAsync(formerClient.Port, (_, _) => Task.FromResult("")));
        Assert.Empty(formerHost.Requests);
    }

    [Fact]
    public async Task Three_wrong_codes_end_the_connection_and_a_right_one_after_a_wrong_one_works()
    {
        await using var host = await Host.StartAsync();
        var client = new Client();
        await AssertFailsAsync(PairingError.TooManyWrongCodes, () => client.PairAsync(host.Port, async (_, _) => Wrong(await host.CodeAsync())));
        Assert.Equal([(3, false), (2, true), (1, true)], client.Requests.Select(request => (request.AttemptsLeft, request.IsRetry)));
        AssertOutcome(PairingError.TooManyWrongCodes, host);
        Assert.Empty(host.Devices.All);
        Assert.Empty(client.Devices.All);

        await new Client().PairAsync(host.Port, async (index, _) => index == 0 ? Wrong(await host.CodeAsync()) : await host.CodeAsync());
        Assert.Single(host.Devices.All);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task A_device_that_only_one_side_trusts_needs_a_code(bool hostForgets)
    {
        await using var host = await Host.StartAsync();
        var client = new Client();
        await client.PairAsync(host.Port, (_, _) => host.CodeAsync());
        var devices = hostForgets ? host.Devices : client.Devices;
        devices.Remove(devices.All[0]);
        await client.PairAsync(host.Port, (_, _) => host.CodeAsync());
        Assert.Equal(2, client.Requests.Count);
        Assert.Single(host.Devices.All);
        Assert.Single(client.Devices.All);
    }

    // Giving up

    [Fact]
    public async Task Declining_tells_the_other_device_at_once_while_its_user_is_typing()
    {
        await using var host = await Host.StartAsync();
        var pairing = new Client().PairAsync(host.Port, (_, cancellationToken) => NeverAsync(cancellationToken));
        await host.CodeAsync();
        host.Pairing.Decline(host.Pairing.Requests[0]);
        Assert.Empty(host.Pairing.Requests);
        await AssertFailsAsync(PairingError.Declined, () => pairing);
        AssertOutcome(PairingError.Declined, host);
    }

    [Fact]
    public async Task A_code_typed_after_the_user_declined_isnt_accepted()
    {
        await using var host = await Host.StartAsync();
        var client = new Client();
        await AssertFailsAsync(PairingError.Declined, () => client.PairAsync(host.Port, async (_, _) =>
        {
            var code = await host.CodeAsync();
            host.Pairing.Decline(host.Pairing.Requests[0]);
            return code;
        }));
        Assert.Empty(host.Devices.All);
        Assert.Empty(client.Devices.All);
    }

    [Fact]
    public async Task Declining_while_a_right_code_is_checked_wins()
    {
        await using var host = await Host.StartAsync();
        await using var connection = await new Client().ConnectAsync(host.Port);
        await connection.SendPairingAsync(new() { Type = PairingMessage.Request, Trusted = false });
        await connection.ReceivePairingAsync();
        var exchange = connection.CreateCodeExchange(await host.CodeAsync(), CodeExchangeRole.TypesCode);
        await connection.SendPairingAsync(new() { Type = PairingMessage.Share, Value = exchange.Share.ToArray() });
        var proof = exchange.CreateProof((await connection.ReceivePairingAsync()).ValueOf(PairingMessage.Share));
        host.Pairing.Decline(host.Pairing.Requests[0]);
        await connection.SendPairingAsync(new() { Type = PairingMessage.Proof, Value = proof.Value.ToArray() });
        await AssertFailsAsync(PairingError.Declined, () => connection.ReceivePairingAsync());
        AssertOutcome(PairingError.Declined, host);
        Assert.Empty(host.Devices.All);
    }

    [Fact]
    public async Task A_code_expires()
    {
        await using var host = await Host.StartAsync(codeLifetime: TimeSpan.FromMilliseconds(200));
        await AssertFailsAsync(PairingError.Expired, () => new Client().PairAsync(host.Port, (_, cancellationToken) => NeverAsync(cancellationToken)));
        Assert.Empty(host.Pairing.Requests);
    }

    [Fact]
    public async Task When_the_user_gives_up_the_code_disappears_from_the_host()
    {
        await using var host = await Host.StartAsync();
        await Assert.ThrowsAsync<TimeZoneNotFoundException>(() => new Client().PairAsync(host.Port, async (_, _) =>
        {
            await host.CodeAsync();
            throw new TimeZoneNotFoundException();
        }));
        AssertOutcome(PairingError.Stopped, host);
        Assert.Empty(host.Pairing.Requests);
    }

    // Limits

    [Fact]
    public async Task Ten_wrong_codes_stop_new_devices_but_trusted_ones_can_still_connect()
    {
        await using var host = await Host.StartAsync();
        var friend = new Client();
        await friend.PairAsync(host.Port, (_, _) => host.CodeAsync());
        for (var index = 0; index < 3; index++)
        {
            await AssertFailsAsync(PairingError.TooManyWrongCodes, () => new Client().PairAsync(host.Port, async (_, _) => Wrong(await host.CodeAsync())));
        }
        // The tenth wrong code is this client's first, so its second isn't checked. The right code
        // that the friend typed doesn't count.
        var tenth = new Client();
        await AssertFailsAsync(PairingError.Unavailable, () => tenth.PairAsync(host.Port, async (_, _) => Wrong(await host.CodeAsync())));
        Assert.Equal(2, tenth.Requests.Count);
        // The host doesn't show a code to the next one.
        var late = new Client();
        await AssertFailsAsync(PairingError.Unavailable, () => late.PairAsync(host.Port, (_, _) => Task.FromResult("")));
        Assert.Empty(late.Requests);
        Assert.Equal("Welcome", await friend.PairAsync(host.Port, (_, _) => Task.FromResult("")));
    }

    [Fact]
    public async Task Only_three_devices_can_wait_at_once_and_one_that_asks_again_replaces_its_request()
    {
        await using var host = await Host.StartAsync();
        var clients = Enumerable.Range(0, 3).Select(_ => new Client()).ToList();
        var waiting = clients.ConvertAll(client => client.PairAsync(host.Port, (_, cancellationToken) => NeverAsync(cancellationToken)));
        await WaitUntilAsync(() => host.Pairing.Requests.Count == 3);
        await AssertFailsAsync(PairingError.Unavailable, () => new Client().PairAsync(host.Port, (_, _) => Task.FromResult("")));

        var before = host.Pairing.Requests;
        await clients[0].PairAsync(host.Port, async (_, _) =>
        {
            await WaitUntilAsync(() => host.Pairing.Requests.Any(request => !before.Contains(request)));
            return host.Pairing.Requests.Single(request => !before.Contains(request)).Code;
        });
        await AssertFailsAsync(PairingError.Expired, () => waiting[0]);
        Assert.Equal(2, host.Pairing.Requests.Count);
        foreach (var request in host.Pairing.Requests)
        {
            host.Pairing.Decline(request);
        }
        await AssertFailsAsync(PairingError.Declined, () => waiting[1]);
        await AssertFailsAsync(PairingError.Declined, () => waiting[2]);
    }

    [Fact]
    public async Task Turning_off_new_devices_refuses_strangers_only()
    {
        await using var host = await Host.StartAsync();
        var friend = new Client();
        await friend.PairAsync(host.Port, (_, _) => host.CodeAsync());
        host.Pairing.AcceptsNewDevices = false;
        await AssertFailsAsync(PairingError.Unavailable, () => new Client().PairAsync(host.Port, (_, _) => Task.FromResult("")));
        Assert.Equal("Welcome", await friend.PairAsync(host.Port, (_, _) => Task.FromResult("")));
    }

    // Devices that misbehave

    [Fact]
    public async Task A_device_that_hangs_up_in_the_middle_of_an_attempt_has_used_it()
    {
        await using var host = await Host.StartAsync();
        for (var index = 0; index < PairingHost.WrongCodeLimit; index++)
        {
            await using var connection = await new Client().ConnectAsync(host.Port);
            await connection.SendPairingAsync(new() { Type = PairingMessage.Request, Trusted = false });
            Assert.Equal(PairingMessage.CodeNeeded, (await connection.ReceivePairingAsync()).Type);
            var exchange = connection.CreateCodeExchange("123456", CodeExchangeRole.TypesCode);
            await connection.SendPairingAsync(new() { Type = PairingMessage.Share, Value = exchange.Share.ToArray() });
            Assert.Equal(PairingMessage.Share, (await connection.ReceivePairingAsync()).Type);
            await connection.FinishAsync();
        }
        await AssertFailsAsync(PairingError.Unavailable, () => new Client().PairAsync(host.Port, (_, _) => Task.FromResult("")));
    }

    [Fact]
    public async Task Claiming_to_be_trusted_or_skipping_the_code_doesnt_let_a_device_in()
    {
        await using var host = await Host.StartAsync();
        await using var claims = await new Client().ConnectAsync(host.Port);
        await claims.SendPairingAsync(new() { Type = PairingMessage.Request, Trusted = true });
        Assert.Equal((PairingMessage.CodeNeeded, 3), await claims.ReceivePairingAsync() is var reply ? (reply.Type, reply.AttemptsLeft) : default);
        await claims.SendPairingAsync(new() { Type = PairingMessage.Proof, Value = new byte[32] });
        await AssertFailsAsync(PairingError.Stopped, () => claims.ReceivePairingAsync());
        Assert.True(host.Outcomes.TryTake(out var outcome, Limit));
        Assert.Equal(ProtocolError.MalformedFrame, Assert.IsType<ProtocolException>(outcome).Error);

        await using var sends = await new Client().ConnectAsync(host.Port);
        await sends.SendAsync(Message.FromText("Let me in"));
        // It finds out that the message was ignored, whether or not it receives.
        Assert.False(await sends.FinishAsync());
        AssertOutcome(PairingError.NotPaired, host);

        await using var receives = await new Client().ConnectAsync(host.Port);
        await receives.SendAsync(Message.FromBytes(new byte[1_000_000]));
        await receives.CloseAsync();
        var ignored = await Assert.ThrowsAsync<ProtocolException>(() => receives.ReceiveAsync().WaitAsync(Limit));
        Assert.Equal(ProtocolError.UnexpectedPairing, ignored.Error);
        Assert.False(await receives.FinishAsync());
        AssertOutcome(PairingError.NotPaired, host);

        await using var sendsLater = await new Client().ConnectAsync(host.Port);
        await sendsLater.SendPairingAsync(new() { Type = PairingMessage.Request, Trusted = false });
        await sendsLater.ReceivePairingAsync();
        await sendsLater.SendAsync(Message.FromText("Let me in"));
        AssertOutcome(PairingError.NotPaired, host);
        Assert.Empty(host.Devices.All);
        Assert.Empty(host.Pairing.Requests);
    }

    /// <summary>Pairs with a host that <paramref name="handler"/> imitates.</summary>
    private static async Task PairWithImpostorAsync(Client client, Func<Connection, CancellationToken, Task> handler)
    {
        var (port, stop, server) = await TestSupport.StartServerAsync(handler);
        try
        {
            await client.PairAsync(port, (_, _) => Task.FromResult("123456"));
        }
        finally
        {
            await stop.CancelAsync();
            await server.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
            stop.Dispose();
        }
    }

    /// <summary>Sends a share for a guessed code, and returns the proof that goes with it.</summary>
    private static async Task<CodeProof> GuessAsync(Connection connection, CancellationToken cancellationToken)
    {
        var share = (await connection.ReceivePairingAsync(cancellationToken)).ValueOf(PairingMessage.Share);
        var exchange = connection.CreateCodeExchange("654321", CodeExchangeRole.ShowsCode);
        await connection.SendPairingAsync(new() { Type = PairingMessage.Share, Value = exchange.Share.ToArray() }, cancellationToken);
        await connection.ReceivePairingAsync(cancellationToken);
        return exchange.CreateProof(share);
    }

    [Fact]
    public async Task A_host_that_doesnt_know_the_code_isnt_trusted_whatever_it_answers()
    {
        var client = new Client();
        await AssertFailsAsync(PairingError.Unverified, () => PairWithImpostorAsync(client, async (connection, cancellationToken) =>
        {
            await connection.ReceivePairingAsync(cancellationToken);
            await connection.SendPairingAsync(new() { Type = PairingMessage.CodeNeeded, AttemptsLeft = 3 }, cancellationToken);
            var proof = await GuessAsync(connection, cancellationToken);
            await connection.SendPairingAsync(new() { Type = PairingMessage.Proof, Value = proof.Value.ToArray() }, cancellationToken);
        }));

        // It can't say that no code is needed, or go on asking for codes.
        var accepted = await Assert.ThrowsAsync<ProtocolException>(() => PairWithImpostorAsync(client, async (connection, cancellationToken) =>
        {
            await connection.ReceivePairingAsync(cancellationToken);
            await connection.SendPairingAsync(new() { Type = PairingMessage.Accepted }, cancellationToken);
            await connection.ReceivePairingAsync(cancellationToken);
        }));
        Assert.Equal(ProtocolError.MalformedFrame, accepted.Error);

        client.Requests.Clear();
        await AssertFailsAsync(PairingError.TooManyWrongCodes, () => PairWithImpostorAsync(client, async (connection, cancellationToken) =>
        {
            await connection.ReceivePairingAsync(cancellationToken);
            await connection.SendPairingAsync(new() { Type = PairingMessage.CodeNeeded, AttemptsLeft = 1000 }, cancellationToken);
            while (true)
            {
                await GuessAsync(connection, cancellationToken);
                await connection.SendPairingAsync(new() { Type = PairingMessage.WrongCode, AttemptsLeft = 999 }, cancellationToken);
            }
        }));
        Assert.Equal([3, 2, 1], client.Requests.Select(request => request.AttemptsLeft));
        Assert.Empty(client.Devices.All);
    }

    [Fact]
    public async Task An_app_that_pairs_and_one_that_doesnt_get_an_error()
    {
        var error = new TaskCompletionSource<ProtocolError>();
        await AssertFailsAsync(PairingError.NotPaired, () => PairWithImpostorAsync(new Client(), async (connection, cancellationToken) =>
        {
            try
            {
                await connection.ReceiveAsync(cancellationToken: cancellationToken);
            }
            catch (ProtocolException exception)
            {
                error.SetResult(exception.Error);
            }
        }));
        Assert.Equal(ProtocolError.UnexpectedPairing, await error.Task.WaitAsync(Limit));
    }

    // Saving and showing

    [Fact]
    public void Trusted_devices_are_saved_and_a_damaged_file_is_an_empty_list()
    {
        var path = Path.Combine(Path.GetTempPath(), $"communicate-{Guid.NewGuid()}.json");
        try
        {
            var devices = new TrustedDevices(path);
            var changes = 0;
            devices.Changed += (_, _) => changes++;
            var phone = new TrustedDevice(new DeviceIdentity().PublicIdentity, "Zoë’s Phone", DateTimeOffset.UtcNow);
            var tablet = phone with { Identity = new DeviceIdentity().PublicIdentity, Name = "Tablet", LastConnectedAt = DateTimeOffset.UtcNow };
            devices.Add(phone);
            devices.Add(tablet);
            Assert.Equal([phone, tablet], new TrustedDevices(path).All);
            devices.Remove(phone);
            Assert.Equal([tablet], new TrustedDevices(path).All);
            Assert.Equal(3, changes);

            File.WriteAllText(path, "[{");
            Assert.Empty(new TrustedDevices(path).All);
            File.WriteAllText(path, """[{"identity":"AAAA","name":"X","pairedAt":"2026-01-01T00:00:00Z"}]""");
            Assert.Empty(new TrustedDevices(path).All);
        }
        finally
        {
            File.Delete(path);
        }
    }

    [Fact]
    public async Task An_identity_can_be_loaded_once_its_file_is_no_longer_locked()
    {
        var path = Path.Combine(Path.GetTempPath(), $"communicate-{Guid.NewGuid()}");
        try
        {
            var identity = DeviceIdentity.LoadOrCreate(path).PublicIdentity;
            Task<DeviceIdentity> loading;
            using (new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
            {
                loading = Task.Run(() => DeviceIdentity.LoadOrCreate(path));
                await Task.Delay(200);
                Assert.False(loading.IsCompleted, "The file was read while it was locked, or loading failed.");
            }
            Assert.Equal(identity, (await loading).PublicIdentity);

            using (new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
            {
                await Assert.ThrowsAsync<IOException>(() => Task.Run(() => DeviceIdentity.LoadOrCreate(path)));
            }
        }
        finally
        {
            File.Delete(path);
        }
    }

    [Fact]
    public async Task An_identity_is_created_once_and_only_the_user_can_read_it()
    {
        var folder = Path.Combine(Path.GetTempPath(), $"communicate-{Guid.NewGuid()}");
        var path = Path.Combine(folder, "identity");
        try
        {
            Directory.CreateDirectory(folder);
            // Several parts of an app may ask at once.
            for (var round = 0; round < 50; round++)
            {
                File.Delete(path);
                using var start = new Barrier(8);
                var identities = await Task.WhenAll(Enumerable.Range(0, 8).Select(_ => Task.Factory.StartNew(
                    () =>
                    {
                        start.SignalAndWait();
                        return DeviceIdentity.LoadOrCreate(path).PublicIdentity;
                    },
                    CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default)));
                Assert.All(identities, identity => Assert.Equal(DeviceIdentity.LoadOrCreate(path).PublicIdentity, identity));
            }
            Assert.Equal([path], Directory.GetFiles(folder));
            if (!OperatingSystem.IsWindows())
            {
                Assert.Equal(UnixFileMode.UserRead | UnixFileMode.UserWrite, File.GetUnixFileMode(path));
            }
            await File.WriteAllTextAsync(path, "damaged");
            Assert.Throws<System.Security.Cryptography.CryptographicException>(() => DeviceIdentity.LoadOrCreate(path));
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    [Theory]
    [InlineData("Zoë’s iPhone 🎹", "Zoë’s iPhone 🎹")]
    [InlineData("  Two\r\nlines\u2028here ", "Two lines here")]
    [InlineData("\u202Edrawkcab", "drawkcab")]
    [InlineData("👩\u200D👩\u200D👧 family", "👩\u200D👩\u200D👧 family")]
    [InlineData("\n\u200B", "Unnamed device")]
    public void Names_are_made_safe_to_show(string name, string shown)
    {
        var identity = new DeviceIdentity().PublicIdentity;
        Assert.Equal(shown, new RemoteDevice(name, identity).Name);
        Assert.Equal(new string('é', 64), new RemoteDevice(new string('é', 100), identity).Name);
    }

    [Theory]
    [InlineData("123 456", "123456")]
    [InlineData(" 12-34-56\n", "123456")]
    [InlineData("١٢٣٤٥٦", "123456")]
    [InlineData("½abc", "")]
    public void Digits_are_read_from_whatever_the_user_typed(string typed, string digits) => Assert.Equal(digits, Pairing.Digits(typed));

    [Fact]
    public void Pairing_frames_have_the_documented_json()
    {
        (PairingMessage Message, string Json)[] messages =
        [
            (new() { Type = PairingMessage.Request, Trusted = true }, """{"trusted":true,"type":"request"}"""),
            (new() { Type = PairingMessage.Request, Trusted = true, CanEnterCode = false }, """{"canEnterCode":false,"trusted":true,"type":"request"}"""),
            (new() { Type = PairingMessage.Accepted }, """{"type":"accepted"}"""),
            (new() { Type = PairingMessage.CodeNeeded, AttemptsLeft = 3 }, """{"attemptsLeft":3,"type":"codeNeeded"}"""),
            (new() { Type = PairingMessage.Share, Value = [1, 2, 255] }, """{"type":"share","value":"AQL/"}"""),
            (new() { Type = PairingMessage.Proof, Value = [1, 2, 255] }, """{"type":"proof","value":"AQL/"}"""),
            (new() { Type = PairingMessage.WrongCode, AttemptsLeft = 0 }, """{"attemptsLeft":0,"type":"wrongCode"}"""),
        ];
        foreach (var (message, json) in messages)
        {
            Assert.Equal(json, Encoding.UTF8.GetString(message.Encode()));
            Assert.Equal(message.Type, PairingMessage.Decode(Encoding.UTF8.GetBytes(json)).Type);
        }
        Assert.Equal("""{"reason":"declined","type":"refused"}""", Encoding.UTF8.GetString(PairingMessage.Refuse(PairingError.Declined).Encode()));
        foreach (var reason in (PairingError[])[PairingError.Declined, PairingError.Expired, PairingError.Unavailable, PairingError.NotTrusted, PairingError.NotPaired])
        {
            Assert.Equal(reason, Assert.Throws<PairingException>(() => PairingMessage.Decode(PairingMessage.Refuse(reason).Encode())).Error);
        }
        Assert.Equal(PairingError.Unavailable, Assert.Throws<PairingException>(() => PairingMessage.Decode("""{"type":"refused","reason":"new"}"""u8)).Error);
        foreach (var json in (string[])["{}", "[]", """{"type":"share"}""", """{"type":"request"}""", """{"type":"other"}"""])
        {
            Assert.Throws<ProtocolException>(() => PairingMessage.Decode(Encoding.UTF8.GetBytes(json)));
        }
    }
}
