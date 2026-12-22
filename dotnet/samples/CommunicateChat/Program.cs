// A command-line chat that talks to Communicate devices: other copies of this program, the
// Swift package's CommunicateDemo app, or any app that uses the "communicate-demo" service type.
//
//   communicate-chat listen [--port N] [--no-bonjour]   Accept connections and chat with them.
//   communicate-chat connect <host> <port>              Connect to a device and chat with it.
//   communicate-chat browse                             List devices on the network (Windows only).
//   communicate-chat echo [--port N] [--no-bonjour]     Send every message back, for testing.
//   communicate-chat send <host> <port> [--text T]... [--file PATH]...
//                                                       Send messages, then print the replies.
//
// Devices pair with a code first. It is shown on the device that was connected to. This program
// forgets the devices it paired with when it quits. With --no-pairing at the end, any of these
// commands talk to apps that don't pair.
//
// While chatting, type a line to send it as text, or "/file PATH" to send a file.

using System.Collections.Concurrent;
using System.Globalization;
using Communicate;

var communicator = new Communicator("communicate-demo");
var pairs = !args.Contains("--no-pairing");
args = [.. args.Where(argument => argument != "--no-pairing")];
var trustedDevices = new TrustedDevices();
var pairing = new PairingHost(trustedDevices);
var shown = new ConcurrentDictionary<PairingRequest, bool>();
pairing.RequestsChanged += (_, _) =>
{
    foreach (var request in pairing.Requests.Where(request => shown.TryAdd(request, true)))
    {
        // Tests read this line to find the code.
        Console.WriteLine($"Code for {request.Device.DisplayName}: {request.Code}");
    }
};
using var quit = new CancellationTokenSource();
Console.CancelKeyPress += (_, eventArgs) =>
{
    eventArgs.Cancel = true;
    quit.Cancel();
};

try
{
    return args switch
    {
        ["listen", .. var options] => await ListenAsync(options),
        ["connect", var host, var port] => await ConnectAsync(host, ParsePort(port)),
        ["browse"] => await BrowseAsync(),
        ["echo", .. var options] => await EchoAsync(options),
        ["send", var host, var port, .. var options] => await SendAsync(host, ParsePort(port), options),
        _ => Usage(),
    };
}
catch (OperationCanceledException)
{
    return 0;
}
catch (Exception exception) when (exception is System.Net.Sockets.SocketException or IOException or ProtocolException or PairingException or ArgumentException or FormatException)
{
    Console.Error.WriteLine(exception.Message);
    return 1;
}

async Task<int> ListenAsync(string[] options)
{
    var connections = new ConcurrentDictionary<Connection, bool>();
    var publishing = communicator.PublishAsync(
        async (connection, cancellationToken) =>
        {
            await AdmitAsync(connection, cancellationToken);
            connections[connection] = true;
            try
            {
                await PrintMessagesAsync(connection, cancellationToken);
            }
            finally
            {
                connections.TryRemove(connection, out _);
            }
        },
        PublishOptions(options),
        quit.Token);

    // Listening only ends by itself when it fails, for example because the port is in use.
    if (await Task.WhenAny(publishing, ChatAsync(() => connections.Keys)) == publishing)
    {
        await publishing;
    }
    quit.Cancel();
    await publishing;
    return 0;
}

async Task<int> ConnectAsync(string host, int port)
{
    var connection = await communicator.ConnectAsync(host, port, quit.Token);
    try
    {
        await PairAsync(connection);
        Console.WriteLine($"Connected to {connection.RemoteEndPoint}. Type a message and press Return.");
        var receiving = ReceiveAsync();
        await ChatAsync(() => [connection]);
        await connection.CloseAsync();
        await receiving;
        await connection.FinishAsync();
        return 0;
    }
    finally
    {
        await connection.DisposeAsync();
    }

    // Prints messages, and connects again each time the connection drops.
    async Task ReceiveAsync()
    {
        while (await PrintMessagesAsync(connection, quit.Token))
        {
            try
            {
                var dropped = connection;
                connection = await dropped.ReconnectAsync(
                    pairs ? trustedDevices : null,
                    onAttempt: attempt => Console.WriteLine($"Connecting again, try {attempt}."),
                    cancellationToken: quit.Token);
                await dropped.DisposeAsync();
                Console.WriteLine($"Connected to {connection} again.");
            }
            catch (Exception exception) when (exception is not OperationCanceledException)
            {
                Console.WriteLine(exception.Message);
                return;
            }
        }
    }
}

async Task<int> BrowseAsync()
{
    Console.WriteLine($"Looking for {communicator.ServiceType} devices. Press Ctrl+C to stop.");
    await foreach (var peers in communicator.BrowseAsync(quit.Token))
    {
        Console.WriteLine(peers.Count == 0 ? "No devices." : string.Join(Environment.NewLine, peers.Select(peer => $"  {peer.Name}  {peer.HostName}:{peer.Port}")));
    }
    return 0;
}

async Task<int> EchoAsync(string[] options)
{
    await communicator.PublishAsync(
        async (connection, cancellationToken) =>
        {
            await AdmitAsync(connection, cancellationToken);
            await foreach (var message in connection.ReceiveAllAsync(cancellationToken))
            {
                var metadata = new Dictionary<string, string>(message.Metadata) { ["echo"] = "true" };
                await connection.SendAsync(message with { Metadata = metadata }, cancellationToken);
            }
        },
        PublishOptions(options),
        quit.Token);
    return 0;
}

async Task<int> SendAsync(string host, int port, string[] options)
{
    var messages = new List<Message>();
    for (var index = 0; index + 1 < options.Length; index += 2)
    {
        messages.Add(options[index] switch
        {
            "--text" => Message.FromText(options[index + 1]),
            "--file" => await Message.FromFileAsync(options[index + 1], quit.Token),
            var option => throw new ArgumentException($"Unknown option {option}."),
        });
    }

    await using var connection = await communicator.ConnectAsync(host, port, quit.Token);
    await PairAsync(connection);
    var printing = PrintMessagesAsync(connection, quit.Token);
    foreach (var message in messages)
    {
        await connection.SendAsync(message, quit.Token);
    }
    await connection.CloseAsync(quit.Token);
    await printing;
    await connection.FinishAsync(cancellationToken: quit.Token);
    return 0;
}

// Lets in a device that connected to this one, once it has paired.
async Task AdmitAsync(Connection connection, CancellationToken cancellationToken)
{
    if (!pairs)
    {
        return;
    }
    try
    {
        var device = await pairing.AdmitAsync(connection, cancellationToken);
        Console.WriteLine($"Paired with {device.Name}.");
    }
    catch (Exception exception) when (exception is PairingException or ProtocolException)
    {
        Console.WriteLine($"{connection.Peer.DisplayName}: {exception.Message}");
        throw;
    }
}

// Pairs with the device that this one connected to.
async Task PairAsync(Connection connection)
{
    if (!pairs)
    {
        return;
    }
    await connection.PairAsync(
        trustedDevices,
        async (request, cancellationToken) =>
        {
            Console.Error.WriteLine(request.IsRetry
                ? $"That code wasn't right. Tries left: {request.AttemptsLeft}."
                : $"Enter the code shown on {request.Device.DisplayName}:");
            return await Task.Run(Console.In.ReadLine, cancellationToken) ?? throw new OperationCanceledException();
        },
        quit.Token);
}

PublishOptions PublishOptions(string[] options) => new()
{
    Port = options.SkipWhile(option => option != "--port").Skip(1).Select(ParsePort).FirstOrDefault(),
    Advertise = !options.Contains("--no-bonjour") && OperatingSystem.IsWindowsVersionAtLeast(10),
    Listening = port =>
    {
        // Tests read this line to find the port.
        Console.WriteLine($"Listening on port {port} as {communicator.Name}.");
        Console.Out.Flush();
    },
};

// Prints each message that arrives until the other side says goodbye. Returns whether the
// connection dropped instead.
static async Task<bool> PrintMessagesAsync(Connection connection, CancellationToken cancellationToken)
{
    try
    {
        await foreach (var message in connection.ReceiveAllAsync(cancellationToken))
        {
            var metadata = message.Metadata.Count == 0 ? "" : " " + string.Join(" ", message.Metadata.Select(pair => $"{pair.Key}={pair.Value}"));
            Console.WriteLine(message.Text is { } text && !message.ContentType.Equals(ContentTypes.Json, StringComparison.Ordinal)
                ? $"{connection}: {text}{metadata}"
                : $"{connection}: {message.ContentType} {message.Content.Length} bytes {message.Name}{metadata}");
        }
        Console.WriteLine($"{connection} said goodbye.");
        return false;
    }
    catch (Exception exception) when (exception is not OperationCanceledException)
    {
        Console.WriteLine($"{connection}: {exception.Message}");
        return Connection.IsDrop(exception);
    }
}

// Reads lines from the console and sends them to every connection until end of input.
async Task ChatAsync(Func<IEnumerable<Connection>> recipients)
{
    // Reading the console blocks its thread even through ReadLineAsync, so it gets its own.
    while (await Task.Run(Console.In.ReadLine).WaitAsync(quit.Token) is { } line)
    {
        if (line.Length == 0)
        {
            continue;
        }
        try
        {
            var message = line.StartsWith("/file ", StringComparison.Ordinal)
                ? await Message.FromFileAsync(line["/file ".Length..].Trim(), quit.Token)
                : Message.FromText(line);
            await Task.WhenAll(recipients().Select(connection => connection.SendAsync(message, quit.Token)));
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or InvalidOperationException)
        {
            Console.WriteLine(exception.Message);
        }
    }
}

static int ParsePort(string value) => int.Parse(value, CultureInfo.InvariantCulture);

static int Usage()
{
    Console.Error.WriteLine("""
        Usage:
          communicate-chat listen [--port N] [--no-bonjour]
          communicate-chat connect <host> <port>
          communicate-chat browse
          communicate-chat echo [--port N] [--no-bonjour]
          communicate-chat send <host> <port> [--text T]... [--file PATH]...
        Add --no-pairing to talk to apps that don't pair.
        """);
    return 1;
}
