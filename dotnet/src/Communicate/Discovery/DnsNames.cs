using System.Text;

namespace Communicate.Discovery;

/// <summary>Converts between instance names and DNS-SD service names.</summary>
internal static class DnsNames
{
    /// <summary>Escapes dots and backslashes in an instance name, as DNS-SD requires.</summary>
    internal static string EscapeInstanceName(string name) =>
        name.Replace("\\", "\\\\", StringComparison.Ordinal).Replace(".", "\\.", StringComparison.Ordinal);

    /// <summary>
    /// Takes the instance name from a full service name such as <c>Studio\ Mac._chat._tcp.local.</c>,
    /// undoing DNS escapes such as <c>\.</c> and <c>\032</c>.
    /// </summary>
    internal static string? InstanceName(string fullName, ServiceType serviceType)
    {
        var suffix = "." + serviceType.QueryName;
        var trimmed = fullName.TrimEnd('.');
        if (!trimmed.EndsWith(suffix, StringComparison.OrdinalIgnoreCase))
        {
            return null;
        }
        var escaped = trimmed[..^suffix.Length];
        var bytes = new List<byte>();
        for (var index = 0; index < escaped.Length; index++)
        {
            if (escaped[index] == '\\' && index + 3 < escaped.Length && char.IsAsciiDigit(escaped[index + 1])
                && char.IsAsciiDigit(escaped[index + 2]) && char.IsAsciiDigit(escaped[index + 3]))
            {
                bytes.Add(byte.Parse(escaped.AsSpan(index + 1, 3), provider: null));
                index += 3;
            }
            else if (escaped[index] == '\\' && index + 1 < escaped.Length)
            {
                index++;
                bytes.AddRange(Encoding.UTF8.GetBytes(escaped[index].ToString()));
            }
            else
            {
                bytes.AddRange(Encoding.UTF8.GetBytes(escaped[index].ToString()));
            }
        }
        return Encoding.UTF8.GetString(bytes.ToArray());
    }
}
