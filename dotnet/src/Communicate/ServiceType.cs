namespace Communicate;

/// <summary>
/// A Bonjour service type that identifies the communicators of one app, such as <c>_chat._tcp</c>.
/// </summary>
/// <remarks>
/// Communicators only find peers that use the same service type. Use the same type as the
/// app's Swift version, which lists it under <c>NSBonjourServices</c> in its Info.plist.
/// </remarks>
public readonly record struct ServiceType
{
    /// <summary>Creates a service type.</summary>
    /// <param name="name">
    /// Either a bare name such as <c>chat</c>, or a full type such as <c>_chat._tcp</c>. A
    /// trailing domain or dot is ignored.
    /// </param>
    public ServiceType(string name)
    {
        ArgumentException.ThrowIfNullOrEmpty(name);
        var trimmed = name.StartsWith('_') ? name[1..] : name;
        var transport = trimmed.IndexOf("._tcp", StringComparison.Ordinal);
        Name = transport >= 0 ? trimmed[..transport] : trimmed;
    }

    /// <summary>The service name without the leading underscore or the transport, such as <c>chat</c>.</summary>
    public string Name { get; }

    /// <summary>The type string Bonjour uses, such as <c>_chat._tcp</c>.</summary>
    public string BonjourType => $"_{Name}._tcp";

    /// <summary>The name to browse for in the <c>local</c> domain, such as <c>_chat._tcp.local</c>.</summary>
    internal string QueryName => $"{BonjourType}.local";

    /// <summary>Creates a service type from a string, in either form the constructor accepts.</summary>
    public static implicit operator ServiceType(string name) => new(name);

    /// <summary>The Bonjour type, such as <c>_chat._tcp</c>.</summary>
    public override string ToString() => BonjourType;
}
