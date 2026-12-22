using System.Diagnostics.CodeAnalysis;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Communicate;

/// <summary>A device that this one has paired with.</summary>
/// <param name="Identity">The public key that the device proves to have each time it connects.</param>
/// <param name="Name">The name the device gave the last time it connected, made safe to show.</param>
/// <param name="PairedAt">When the devices last paired with a code.</param>
/// <param name="LastConnectedAt">When the device was last recognized.</param>
public sealed record TrustedDevice(
    PublicIdentity Identity,
    string Name,
    DateTimeOffset PairedAt,
    DateTimeOffset? LastConnectedAt = null);

/// <summary>
/// The devices that this one has paired with. They can connect again without a code.
/// </summary>
/// <remarks>
/// <para>
/// <see cref="PairingHost.AdmitAsync"/> and <see cref="Connection.PairAsync"/> read the list and
/// add to it. Use one list for both, so that a device that paired can connect in either direction.
/// Show <see cref="All"/> to the user and let them remove devices with <see cref="Remove"/>.
/// </para>
/// <para>
/// The list holds public keys and names, which aren't secret. Anyone who can change the file can
/// add a device to it, so keep it where only the user can write, such as their app data folder.
/// </para>
/// <para>Several threads can use the list at once.</para>
/// </remarks>
public sealed class TrustedDevices
{
    private readonly Lock gate = new();
    private readonly string? path;
    private List<TrustedDevice> devices = [];

    /// <summary>Creates a list that is saved in a JSON file.</summary>
    /// <param name="path">The file, which doesn't have to exist yet. Pass <see langword="null"/> to keep the list only in memory.</param>
    /// <exception cref="IOException">The file exists and couldn't be read.</exception>
    public TrustedDevices(string? path = null)
    {
        this.path = path;
        if (path is null || !File.Exists(path))
        {
            return;
        }
        try
        {
            var saved = JsonSerializer.Deserialize(File.ReadAllBytes(path), TrustedDevicesJsonContext.Default.ListSavedDevice);
            devices = [.. (saved ?? []).Select(device => new TrustedDevice(
                PublicIdentity.FromRawRepresentation(device.Identity), device.Name, device.PairedAt, device.LastConnectedAt))];
        }
        catch (Exception exception) when (exception is JsonException or CryptographicException)
        {
            // The file is damaged. The devices have to pair again.
        }
    }

    /// <summary>Raised after the list changes, on whichever thread changed it.</summary>
    public event EventHandler? Changed;

    /// <summary>Every trusted device, in the order they were paired.</summary>
    public IReadOnlyList<TrustedDevice> All
    {
        get
        {
            lock (gate)
            {
                return devices;
            }
        }
    }

    /// <summary>Whether the device with this identity is trusted.</summary>
    public bool Contains(PublicIdentity identity) => All.Any(device => device.Identity.Equals(identity));

    /// <summary>
    /// Stops trusting a device, which must then pair again. A connection that is already open stays
    /// open, so close it too.
    /// </summary>
    public void Remove(TrustedDevice device)
    {
        ArgumentNullException.ThrowIfNull(device);
        Change(devices => devices.RemoveAll(other => other.Identity.Equals(device.Identity)));
    }

    /// <summary>Trusts a device, replacing what was saved about it before.</summary>
    /// <remarks>
    /// Pairing calls this for you. Call it only if you have checked in some other way whose device
    /// has this identity.
    /// </remarks>
    public void Add(TrustedDevice device)
    {
        ArgumentNullException.ThrowIfNull(device);
        Change(devices =>
        {
            devices.RemoveAll(other => other.Identity.Equals(device.Identity));
            devices.Add(device);
        });
    }

    /// <summary>
    /// Notes that a trusted device connected, and the name it gave. Returns <see langword="false"/>
    /// if the device isn't trusted.
    /// </summary>
    internal bool TryRecognize(RemoteDevice device, [NotNullWhen(true)] out TrustedDevice? trusted)
    {
        TrustedDevice? found = null;
        if (Contains(device.Identity))
        {
            Change(devices =>
            {
                var index = devices.FindIndex(other => other.Identity.Equals(device.Identity));
                if (index >= 0)
                {
                    found = devices[index] = devices[index] with { Name = device.DisplayName, LastConnectedAt = DateTimeOffset.UtcNow };
                }
            });
        }
        trusted = found;
        return found is not null;
    }

    /// <summary>Trusts a device whose code was right.</summary>
    internal TrustedDevice Trust(RemoteDevice device)
    {
        var trusted = new TrustedDevice(device.Identity, device.DisplayName, DateTimeOffset.UtcNow, DateTimeOffset.UtcNow);
        Add(trusted);
        return trusted;
    }

    private void Change(Action<List<TrustedDevice>> change)
    {
        lock (gate)
        {
            // Callers of All keep the list they got.
            var changed = new List<TrustedDevice>(devices);
            change(changed);
            devices = changed;
            Save();
        }
        Changed?.Invoke(this, EventArgs.Empty);
    }

    private void Save()
    {
        if (path is null)
        {
            return;
        }
        var saved = devices.ConvertAll(device => new SavedDevice(device.Identity.RawRepresentation.ToArray(), device.Name, device.PairedAt, device.LastConnectedAt));
        // Replacing the file in one step keeps the old list if the app stops halfway.
        var temporary = path + ".new";
        File.WriteAllBytes(temporary, JsonSerializer.SerializeToUtf8Bytes(saved, TrustedDevicesJsonContext.Default.ListSavedDevice));
        File.Move(temporary, path, overwrite: true);
    }
}

internal sealed record SavedDevice(byte[] Identity, string Name, DateTimeOffset PairedAt, DateTimeOffset? LastConnectedAt);

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, WriteIndented = true)]
[JsonSerializable(typeof(List<SavedDevice>))]
internal sealed partial class TrustedDevicesJsonContext : JsonSerializerContext;
