namespace Communicate.Discovery;

/// <summary>Converts between device names and the service names that Windows' DNS-SD functions use.</summary>
/// <remarks>
/// Those functions don't use the escapes that DNS has for dots inside a name. They report a device
/// called "Mac No. 1" as <c>Mac No. 1._chat._tcp.local</c>, and they treat a backslash as an
/// ordinary character.
/// </remarks>
internal static class DnsNames
{
    /// <summary>
    /// The name to advertise for a device. Windows would split a name at a dot and advertise a
    /// broken service, so dots become hyphens. Devices learn the exact name when they connect.
    /// </summary>
    internal static string AdvertisedName(string name) => name.Replace('.', '-');

    /// <summary>
    /// Takes the device's name from a full service name such as <c>Studio Mac._chat._tcp.local</c>.
    /// </summary>
    internal static string? InstanceName(string fullName, ServiceType serviceType)
    {
        var suffix = "." + serviceType.QueryName;
        var trimmed = fullName.TrimEnd('.');
        return trimmed.Length > suffix.Length && trimmed.EndsWith(suffix, StringComparison.OrdinalIgnoreCase)
            ? trimmed[..^suffix.Length]
            : null;
    }
}
