using System.Net;

namespace Communicate;

/// <summary>A communicator found on the local network.</summary>
/// <param name="Name">The name the peer published, such as the device name.</param>
/// <param name="ServiceType">The Bonjour service type the peer published.</param>
/// <param name="HostName">The peer's host name, such as <c>Studio-Mac.local</c>.</param>
/// <param name="Port">The port the peer listens on.</param>
/// <param name="Addresses">The peer's IP addresses, if discovery found them.</param>
/// <param name="TxtRecord">The key-value pairs the peer published in its TXT record.</param>
public sealed record Peer(
    string Name,
    ServiceType ServiceType,
    string HostName,
    int Port,
    IReadOnlyList<IPAddress> Addresses,
    IReadOnlyDictionary<string, string> TxtRecord)
{
    /// <summary>Identifies the peer by its name and service type, which Bonjour keeps unique.</summary>
    public string Id => $"{Name}.{ServiceType.BonjourType}.local";

    /// <summary>The peer's name.</summary>
    public override string ToString() => Name;
}
