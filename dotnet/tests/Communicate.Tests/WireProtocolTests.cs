using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;
using System.Text;
using Communicate.Discovery;
using static Communicate.Tests.TestSupport;

namespace Communicate.Tests;

public class WireProtocolTests
{
    [Fact]
    public async Task A_connection_writes_exactly_the_documented_bytes()
    {
        var vectors = EncryptionVectors.Load();
        var expected = Convert.FromHexString(vectors.Session.InitiatorStream);
        var (port, server) = StartRawServer(async socket =>
        {
            await socket.SendAsync(Convert.FromHexString(vectors.Session.ResponderStream));
            Assert.Equal(expected, await ReadExactlyAsync(socket, expected.Length));
        });

        var client = new Socket(SocketType.Stream, ProtocolType.Tcp);
        await client.ConnectAsync(IPAddress.Loopback, port);
        await using var connection = await Connection.OpenAsync(
            client,
            isInitiator: true,
            "A",
            DeviceIdentity.FromSecretRepresentation(Convert.FromHexString(vectors.Handshake.InitiatorIdentity)),
            1000,
            CancellationToken.None,
            Convert.FromHexString(vectors.Handshake.InitiatorEphemeral),
            Convert.FromHexString(vectors.Handshake.Kem.Seed));
        Assert.Equal("B", connection.Device.Name);
        await connection.SendAsync(Message.FromText("Hi"));
        await connection.CloseAsync();
        await server;
    }

    [Fact]
    public void Headers_include_name_and_sorted_metadata_only_when_set()
    {
        var message = new Message(ContentTypes.Png, new byte[3], "beach.png", new Dictionary<string, string> { ["z"] = "1", ["album"] = "Holiday" });
        Assert.Equal(
            """{"contentType":"public.png","id":7,"length":3,"metadata":{"album":"Holiday","z":"1"},"name":"beach.png"}""",
            Encoding.UTF8.GetString(WireProtocol.EncodeHeader(message, 7)));
    }

    [Fact]
    public void Large_content_is_split_into_chunks_of_at_most_ChunkSize_bytes()
    {
        var frames = WireProtocol.EncodeMessage(Message.FromBytes(new byte[(WireProtocol.ChunkSize * 2) + 10]), 7).ToList();
        Assert.Equal([FrameType.Header, FrameType.Chunk, FrameType.Chunk, FrameType.Chunk], frames.Select(frame => frame.Type));
        Assert.Equal([WireProtocol.ChunkSize, WireProtocol.ChunkSize, 10], frames.Skip(1).Select(frame => frame.Value.Length - 4));
        Assert.All(frames.Skip(1), frame => Assert.Equal(7u, BinaryPrimitives.ReadUInt32BigEndian(frame.Value)));
    }

    [Fact]
    public void The_assembler_rebuilds_interleaved_messages_and_reports_progress()
    {
        var big = Message.FromBytes(Enumerable.Range(0, WireProtocol.ChunkSize + 100).Select(index => (byte)index).ToArray(), "big.bin");
        var small = new Message(ContentTypes.Json, "{}"u8.ToArray(), metadata: new Dictionary<string, string> { ["k"] = "v" });
        var bigFrames = WireProtocol.EncodeMessage(big, 1).ToList();
        var smallFrames = WireProtocol.EncodeMessage(small, 2).ToList();

        var assembler = new MessageAssembler();
        var messages = new List<Message>();
        var progress = new List<double>();
        foreach (var (type, value) in new[] { bigFrames[0], bigFrames[1], smallFrames[0], smallFrames[1], bigFrames[2] })
        {
            if (assembler.Add(type, value, out var transfer) is { } message)
            {
                messages.Add(message);
            }
            progress.Add(transfer.FractionCompleted);
        }
        Assert.Equal([small, big], messages);
        Assert.Equal([0, (double)WireProtocol.ChunkSize / big.Content.Length, 0, 1, 1], progress);
    }

    [Fact]
    public void An_empty_message_arrives_as_soon_as_its_header_does()
    {
        var message = new MessageAssembler().Add(FrameType.Header, WireProtocol.EncodeHeader(Message.FromText(""), 1), out _);
        Assert.Equal("", message?.Text);
    }

    [Fact]
    public void The_assembler_rejects_broken_streams()
    {
        var assembler = new MessageAssembler { MaximumContentLength = 10 };
        Assert.Equal(ProtocolError.ChunkWithoutHeader, Assert.Throws<ProtocolException>(() => assembler.Add(FrameType.Chunk, [0, 0, 0, 9, 1], out _)).Error);
        Assert.Equal(ProtocolError.MessageTooLarge, Assert.Throws<ProtocolException>(() => assembler.Add(FrameType.Header, WireProtocol.EncodeHeader(Message.FromBytes(new byte[11]), 1), out _)).Error);
        assembler.Add(FrameType.Header, WireProtocol.EncodeHeader(Message.FromBytes(new byte[2]), 2), out _);
        Assert.Equal(ProtocolError.DuplicateMessageId, Assert.Throws<ProtocolException>(() => assembler.Add(FrameType.Header, WireProtocol.EncodeHeader(Message.FromBytes(new byte[2]), 2), out _)).Error);
        Assert.Equal(ProtocolError.MalformedFrame, Assert.Throws<ProtocolException>(() => assembler.Add(FrameType.Chunk, [0, 0, 0, 2, 1, 2, 3], out _)).Error);
        Assert.Equal(ProtocolError.UnexpectedHello, Assert.Throws<ProtocolException>(() => assembler.Add(FrameType.Hello, [], out _)).Error);
    }

    [Fact]
    public void Hellos_from_other_protocols_and_versions_are_rejected()
    {
        Assert.Equal(ProtocolError.NotCommunicate, Assert.Throws<ProtocolException>(() => WireProtocol.CheckHello("""{"protocolName":"other","version":1}"""u8)).Error);
        var version = Assert.Throws<ProtocolException>(() => WireProtocol.CheckHello("""{"protocolName":"communicate","version":2}"""u8));
        Assert.Equal((ProtocolError.UnsupportedVersion, 2L), (version.Error, version.Value));
        Assert.Equal(ProtocolError.MalformedFrame, Assert.Throws<ProtocolException>(() => WireProtocol.CheckHello("nope"u8)).Error);
        WireProtocol.CheckHello("""{"version":1,"protocolName":"communicate","extra":true}"""u8);
    }
}

public class MessageTests
{
    private sealed record Point(int X, int Y);

    [Fact]
    public async Task Helpers_set_the_content_type_and_name()
    {
        Assert.Equal(ContentTypes.Utf8PlainText, Message.FromText("a").ContentType);
        Assert.Equal(new Point(1, 2), Message.FromJson(new Point(1, 2)).ReadJson<Point>());
        Assert.True(Message.FromImage(Array.Empty<byte>()).IsImage);
        Assert.Null(Message.FromBytes(Array.Empty<byte>()).Text);

        var path = Path.Combine(Path.GetTempPath(), $"communicate-{Guid.NewGuid()}.txt");
        await File.WriteAllTextAsync(path, "contents");
        try
        {
            var message = await Message.FromFileAsync(path);
            Assert.Equal((ContentTypes.Utf8PlainText, Path.GetFileName(path), "contents"), (message.ContentType, message.Name, message.Text));
        }
        finally
        {
            File.Delete(path);
        }
    }

    [Theory]
    [InlineData("Holiday photo.jpg", "Holiday photo.jpg")]
    [InlineData("../../evil.txt", "evil.txt")]
    [InlineData("C:\\Windows\\evil.dll", "evil.dll")]
    [InlineData("what?\n<1>.txt", "what---1-.txt")]
    [InlineData("file.txt:stream", "file.txt-stream")]
    [InlineData("CON.txt", "_CON.txt")]
    [InlineData("Console.txt", "Console.txt")]
    [InlineData(" name. . ", "name")]
    [InlineData("..", null)]
    [InlineData("folder/", null)]
    [InlineData(null, null)]
    public void File_names_cant_lead_out_of_a_folder(string? name, string? fileName) =>
        Assert.Equal(fileName, Message.FromBytes(Array.Empty<byte>(), name).FileName);

    [Theory]
    [InlineData("chat", "_chat._tcp")]
    [InlineData("_chat._tcp", "_chat._tcp")]
    [InlineData("_chat._tcp.local.", "_chat._tcp")]
    public void Service_types_accept_bare_names_and_full_Bonjour_types(string input, string bonjourType)
    {
        ServiceType serviceType = input;
        Assert.Equal(bonjourType, serviceType.BonjourType);
        Assert.Equal($"{bonjourType}.local", serviceType.QueryName);
    }

    [Theory]
    [InlineData("Studio Mac._chat._tcp.local", "Studio Mac")]
    [InlineData("Studio Mac._CHAT._tcp.local.", "Studio Mac")]
    [InlineData("Mac No. 1._chat._tcp.local", "Mac No. 1")]
    [InlineData("Zoë’s iPhone 🎹._chat._tcp.local", "Zoë’s iPhone 🎹")]
    [InlineData("Other._other._tcp.local", null)]
    [InlineData("._chat._tcp.local", null)]
    public void Device_names_are_read_from_full_service_names(string fullName, string? expected) =>
        Assert.Equal(expected, DnsNames.InstanceName(fullName, "chat"));

    [Fact]
    public void Dots_in_advertised_names_become_hyphens() =>
        Assert.Equal("PC No- 1", DnsNames.AdvertisedName("PC No. 1"));
}
