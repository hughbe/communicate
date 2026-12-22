using System.Buffers.Binary;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;

namespace Communicate.Tests;

/// <summary>
/// Answers Bonjour questions as Apple devices do, for devices with the given names. Like them, it
/// ignores the difference between capital and small letters only for the letters A to Z.
/// </summary>
internal sealed class FakeAppleDevices : IDisposable
{
    private const ushort A = 1, Ptr = 12, Txt = 16, Srv = 33, Any = 255;

    private static readonly IPEndPoint Group = new(IPAddress.Parse("224.0.0.251"), 5353);

    private readonly Socket socket = new(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
    private readonly string[] type;
    private readonly string[] names;
    private readonly int port;
    private readonly bool sendsEverything;
    private readonly IPAddress address = LocalAddress();

    /// <param name="serviceType">The service type that the devices advertise.</param>
    /// <param name="names">The devices' names.</param>
    /// <param name="port">The port of every device.</param>
    /// <param name="sendsEverything">Whether an answer with a name also has the port, details and address.</param>
    public FakeAppleDevices(ServiceType serviceType, string[] names, int port, bool sendsEverything = true)
    {
        type = [.. serviceType.BonjourType.Split('.'), "local"];
        this.names = names;
        this.port = port;
        this.sendsEverything = sendsEverything;
        socket.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
        socket.Bind(new IPEndPoint(IPAddress.Any, Group.Port));
        socket.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.AddMembership, new MulticastOption(Group.Address, address));
        socket.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastInterface, address.GetAddressBytes());
        socket.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastTimeToLive, 255);
        _ = Task.Run(AnswerAsync);
    }

    public void Dispose() => socket.Dispose();

    /// <summary>This computer's address on the network that it uses to reach others.</summary>
    private static IPAddress LocalAddress() => NetworkInterface.GetAllNetworkInterfaces()
        .Where(network => network.OperationalStatus == OperationalStatus.Up)
        .Select(network => network.GetIPProperties())
        .Where(properties => properties.GatewayAddresses.Count > 0)
        .SelectMany(properties => properties.UnicastAddresses)
        .First(unicast => unicast.Address.AddressFamily == AddressFamily.InterNetwork).Address;

    private async Task AnswerAsync()
    {
        var buffer = new byte[9000];
        try
        {
            while (true)
            {
                var length = await socket.ReceiveAsync(buffer);
                if (Answer(buffer.AsSpan(0, length)) is { } answer)
                {
                    await socket.SendToAsync(answer, Group);
                }
            }
        }
        catch (Exception exception) when (exception is ObjectDisposedException or SocketException)
        {
        }
    }

    private byte[]? Answer(ReadOnlySpan<byte> packet)
    {
        // Answers have the first bit of the flags set. Only questions are of interest.
        if (packet.Length < 12 || (packet[2] & 0x80) != 0)
        {
            return null;
        }
        var answers = new List<byte[]>();
        var additional = new List<byte[]>();
        var offset = 12;
        for (var count = BinaryPrimitives.ReadUInt16BigEndian(packet[4..]); count > 0; count--)
        {
            var question = ReadName(packet, ref offset);
            var kind = BinaryPrimitives.ReadUInt16BigEndian(packet[offset..]);
            offset += 4;
            for (var index = 0; index < names.Length; index++)
            {
                string[] service = [names[index], .. type];
                string[] host = [$"Fake-Device-{index}", "local"];
                byte[] pointer = Record(type, Ptr, Name(service));
                byte[] location = Record(service, Srv, [0, 0, 0, 0, (byte)(port >> 8), (byte)port, .. Name(host)]);
                byte[] details = Record(service, Txt, [.. Text("room=Küche"), .. Text("flag")]);
                byte[] ip = Record(host, A, address.GetAddressBytes());
                if (IsSame(question, type) && kind is Ptr or Any)
                {
                    answers.Add(pointer);
                    if (sendsEverything)
                    {
                        additional.AddRange([location, details, ip]);
                    }
                }
                else if (IsSame(question, service))
                {
                    if (kind is Srv or Any)
                    {
                        answers.Add(location);
                    }
                    if (kind is Txt or Any)
                    {
                        answers.Add(details);
                    }
                    additional.Add(ip);
                }
                else if (IsSame(question, host) && kind is A or Any)
                {
                    answers.Add(ip);
                }
            }
        }
        return answers.Count == 0
            ? null
            : [0, 0, 0x84, 0, 0, 0, 0, (byte)answers.Count, 0, 0, 0, (byte)additional.Count, .. answers.Concat(additional).SelectMany(record => record)];
    }

    private static bool IsSame(string[] left, string[] right) =>
        left.Length == right.Length && left.Zip(right).All(pair => Ascii.EqualsIgnoreCase(pair.First, pair.Second) || pair.First == pair.Second);

    private static string[] ReadName(ReadOnlySpan<byte> packet, ref int offset)
    {
        var labels = new List<string>();
        var position = offset;
        var jumped = false;
        while (packet[position] != 0)
        {
            if (packet[position] >= 0xC0)
            {
                // The rest of the name is at an earlier place in the packet.
                if (!jumped)
                {
                    offset = position + 2;
                }
                jumped = true;
                position = BinaryPrimitives.ReadUInt16BigEndian(packet[position..]) & 0x3FFF;
                continue;
            }
            labels.Add(Encoding.UTF8.GetString(packet.Slice(position + 1, packet[position])));
            position += 1 + packet[position];
        }
        if (!jumped)
        {
            offset = position + 1;
        }
        return [.. labels];
    }

    private static byte[] Text(string value) => [(byte)Encoding.UTF8.GetByteCount(value), .. Encoding.UTF8.GetBytes(value)];

    private static byte[] Name(string[] labels) => [.. labels.SelectMany(Text), 0];

    private static byte[] Record(string[] name, ushort type, byte[] data) =>
        [.. Name(name), 0, (byte)type, 0, 1, 0, 0, 0, 120, (byte)(data.Length >> 8), (byte)data.Length, .. data];
}
