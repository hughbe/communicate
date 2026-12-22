using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;
using System.Text;

namespace Communicate.Tests;

internal static class TestSupport
{
    /// <summary>One frame: a one-byte type, a four-byte big-endian length, then the value.</summary>
    public static byte[] Frame(int type, byte[] value)
    {
        var frame = new byte[5 + value.Length];
        frame[0] = (byte)type;
        BinaryPrimitives.WriteUInt32BigEndian(frame.AsSpan(1), (uint)value.Length);
        value.CopyTo(frame, 5);
        return frame;
    }

    public static byte[] Frame(int type, string json) => Frame(type, Encoding.UTF8.GetBytes(json));

    public static byte[] Concat(params byte[][] parts) => parts.SelectMany(part => part).ToArray();

    /// <summary>A TCP listener on a free localhost port that hands the first connection's socket to <paramref name="handler"/>.</summary>
    public static (int Port, Task Server) StartRawServer(Func<Socket, Task> handler)
    {
        var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        var port = ((IPEndPoint)listener.LocalEndpoint).Port;
        var server = Task.Run(async () =>
        {
            using var socket = await listener.AcceptSocketAsync();
            listener.Stop();
            await handler(socket);
        });
        return (port, server);
    }

    /// <summary>Reads exactly <paramref name="count"/> bytes.</summary>
    public static async Task<byte[]> ReadExactlyAsync(Socket socket, int count)
    {
        var buffer = new byte[count];
        var received = 0;
        while (received < count)
        {
            var read = await socket.ReceiveAsync(buffer.AsMemory(received));
            if (read == 0)
            {
                break;
            }
            received += read;
        }
        return buffer[..received];
    }

    /// <summary>
    /// Reads everything until the other side shuts down its sending half. A Communicate
    /// connection only does that after both sides have said goodbye.
    /// </summary>
    public static async Task<byte[]> ReadAllAsync(Socket socket)
    {
        // Reads from the socket directly, because NetworkStream refuses a socket whose sending
        // half is shut down.
        using var buffer = new MemoryStream();
        var chunk = new byte[64 * 1024];
        int count;
        while ((count = await socket.ReceiveAsync(chunk)) > 0)
        {
            buffer.Write(chunk, 0, count);
        }
        return buffer.ToArray();
    }

    /// <summary>
    /// Starts a communicator on a free localhost port without Bonjour. Returns its port and a
    /// token source that stops it.
    /// </summary>
    public static async Task<(int Port, CancellationTokenSource Stop, Task Server)> StartServerAsync(
        Func<Connection, CancellationToken, Task> handler, string name = "Server")
    {
        var communicator = new Communicator("test", name);
        var ready = new TaskCompletionSource<int>();
        var stop = new CancellationTokenSource();
        var server = communicator.PublishAsync(
            handler,
            new PublishOptions { Advertise = false, Listening = port => ready.SetResult(port) },
            stop.Token);
        var finished = await Task.WhenAny(ready.Task, server);
        await finished;
        return (await ready.Task, stop, server);
    }

    /// <summary>Echoes every message back with "echo" added to its metadata, then says goodbye.</summary>
    public static async Task EchoAsync(Connection connection, CancellationToken cancellationToken)
    {
        await foreach (var message in connection.ReceiveAllAsync(cancellationToken))
        {
            var metadata = new Dictionary<string, string>(message.Metadata) { ["echo"] = "true" };
            await connection.SendAsync(message with { Metadata = metadata }, cancellationToken);
        }
    }
}
