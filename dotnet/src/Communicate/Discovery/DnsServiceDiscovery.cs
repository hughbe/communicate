using System.ComponentModel;
using System.Net;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text;

namespace Communicate.Discovery;

/// <summary>
/// Bonjour advertising and browsing with the DNS-SD functions in Windows' dnsapi.dll, which
/// Windows 10 and later provide.
/// </summary>
/// <remarks>
/// The native functions report results on Windows thread-pool threads through callbacks. Each
/// operation passes a <see cref="GCHandle"/> to its managed object as the callback context.
/// Native memory that Windows may still read is only freed once Windows reports that the
/// operation has finished, so a cancelled operation whose callback never runs leaks a few
/// hundred bytes rather than risking a crash.
/// </remarks>
[SupportedOSPlatform("windows10.0")]
internal static class DnsServiceDiscovery
{
    internal const string UnsupportedMessage =
        "Bonjour discovery is only available on Windows 10 and later. Connect with a host name and port instead.";

    public static async Task<IAsyncDisposable> RegisterAsync(
        string name,
        ServiceType serviceType,
        int port,
        IReadOnlyDictionary<string, string>? txtRecord,
        CancellationToken cancellationToken)
    {
        var registration = new Registration(name, serviceType, port, txtRecord ?? new Dictionary<string, string>());
        try
        {
            await registration.Registered.Task.WaitAsync(cancellationToken).ConfigureAwait(false);
        }
        catch
        {
            await registration.DisposeAsync().ConfigureAwait(false);
            throw;
        }
        return registration;
    }

    public static IDisposable Browse(ServiceType serviceType, Action<IReadOnlyList<Peer>> onChange) =>
        new Browser(serviceType, onChange);

    // Registration

    private sealed unsafe class Registration : IAsyncDisposable
    {
        private readonly Native.DNS_SERVICE_REGISTER_REQUEST* request;
        private readonly GCHandle handle;
        private volatile bool deregistering;
        private readonly TaskCompletionSource deregistered = new(TaskCreationOptions.RunContinuationsAsynchronously);

        public TaskCompletionSource Registered { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);

        public Registration(string name, ServiceType serviceType, int port, IReadOnlyDictionary<string, string> txtRecord)
        {
            var instanceName = $"{DnsNames.EscapeInstanceName(name)}.{serviceType.QueryName}";
            var hostName = $"{Dns.GetHostName()}.local";
            var keys = txtRecord.Keys.ToArray();
            var values = keys.Select(key => txtRecord[key]).ToArray();

            Native.DNS_SERVICE_INSTANCE* instance;
            using (var strings = new NativeStrings())
            {
                var keyPointers = stackalloc char*[keys.Length];
                var valuePointers = stackalloc char*[keys.Length];
                for (var index = 0; index < keys.Length; index++)
                {
                    keyPointers[index] = strings.Add(keys[index]);
                    valuePointers[index] = strings.Add(values[index]);
                }
                // DnsServiceConstructInstance copies the strings into the instance it allocates.
                instance = Native.DnsServiceConstructInstance(
                    strings.Add(instanceName), strings.Add(hostName), null, null,
                    checked((ushort)port), 0, 0, (uint)keys.Length, keyPointers, valuePointers);
            }
            if (instance is null)
            {
                throw new Win32Exception(Marshal.GetLastPInvokeError());
            }

            handle = GCHandle.Alloc(this);
            request = (Native.DNS_SERVICE_REGISTER_REQUEST*)NativeMemory.AllocZeroed((nuint)sizeof(Native.DNS_SERVICE_REGISTER_REQUEST));
            request->Version = Native.DNS_QUERY_REQUEST_VERSION1;
            request->pServiceInstance = instance;
            request->pRegisterCompletionCallback = &OnComplete;
            request->pQueryContext = (void*)GCHandle.ToIntPtr(handle);

            var status = Native.DnsServiceRegister(request, null);
            if (status != Native.DNS_REQUEST_PENDING)
            {
                Free();
                throw new Win32Exception((int)status);
            }
        }

        [UnmanagedCallersOnly]
        private static void OnComplete(uint status, void* context, Native.DNS_SERVICE_INSTANCE* instance)
        {
            // The instance passed here is not freed, because the documentation does not say
            // whether it is a copy or the instance in the request.
            if (GCHandle.FromIntPtr((nint)context).Target is not Registration registration)
            {
                return;
            }
            if (registration.deregistering)
            {
                registration.deregistered.TrySetResult();
            }
            else if (status == 0)
            {
                registration.Registered.TrySetResult();
            }
            else
            {
                registration.Registered.TrySetException(new Win32Exception((int)status));
            }
        }

        public ValueTask DisposeAsync()
        {
            if (deregistering)
            {
                return ValueTask.CompletedTask;
            }
            deregistering = true;
            if (Native.DnsServiceDeRegister(request, null) != Native.DNS_REQUEST_PENDING)
            {
                Free();
                return ValueTask.CompletedTask;
            }
            return new ValueTask(FreeWhenDeregisteredAsync(deregistered.Task, Free));
        }

        private void Free()
        {
            Native.DnsServiceFreeInstance(request->pServiceInstance);
            NativeMemory.Free(request);
            handle.Free();
        }
    }

    /// <summary>
    /// Frees a registration's memory once Windows confirms it has deregistered. If Windows does
    /// not answer within five seconds, the memory is leaked, because Windows may still read it.
    /// </summary>
    private static async Task FreeWhenDeregisteredAsync(Task deregistered, Action free)
    {
        try
        {
            await deregistered.WaitAsync(TimeSpan.FromSeconds(5)).ConfigureAwait(false);
            free();
        }
        catch (TimeoutException)
        {
        }
    }

    // Browsing

    private sealed unsafe class Browser : IDisposable
    {
        private readonly ServiceType serviceType;
        private readonly Action<IReadOnlyList<Peer>> onChange;
        private readonly object gate = new();
        private readonly Dictionary<string, Peer> peers = new(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, Resolution> resolutions = new(StringComparer.OrdinalIgnoreCase);
        private readonly Native.DNS_SERVICE_BROWSE_REQUEST* request;
        private readonly Native.DNS_SERVICE_CANCEL* cancel;
        private readonly char* queryName;
        private readonly GCHandle handle;
        private bool disposed;

        public Browser(ServiceType serviceType, Action<IReadOnlyList<Peer>> onChange)
        {
            this.serviceType = serviceType;
            this.onChange = onChange;
            handle = GCHandle.Alloc(this);
            queryName = (char*)Marshal.StringToHGlobalUni(serviceType.QueryName);
            cancel = (Native.DNS_SERVICE_CANCEL*)NativeMemory.AllocZeroed((nuint)sizeof(Native.DNS_SERVICE_CANCEL));
            request = (Native.DNS_SERVICE_BROWSE_REQUEST*)NativeMemory.AllocZeroed((nuint)sizeof(Native.DNS_SERVICE_BROWSE_REQUEST));
            request->Version = Native.DNS_QUERY_REQUEST_VERSION1;
            request->QueryName = queryName;
            request->pBrowseCallback = &OnBrowse;
            request->pQueryContext = (void*)GCHandle.ToIntPtr(handle);

            var status = Native.DnsServiceBrowse(request, cancel);
            if (status != Native.DNS_REQUEST_PENDING)
            {
                Free();
                throw new Win32Exception(status);
            }
        }

        [UnmanagedCallersOnly]
        private static void OnBrowse(uint status, void* context, Native.DNS_RECORD* records)
        {
            if (GCHandle.FromIntPtr((nint)context).Target is not Browser browser)
            {
                return;
            }
            try
            {
                if (status == Native.ERROR_CANCELLED && browser.disposed)
                {
                    browser.Free();
                    return;
                }
                for (var record = records; record is not null; record = record->pNext)
                {
                    if (record->wType == Native.DNS_TYPE_PTR && record->pNameHost is not null)
                    {
                        browser.Found(new string(record->pNameHost), isRemoved: record->dwTtl == 0);
                    }
                }
            }
            finally
            {
                if (records is not null)
                {
                    Native.DnsRecordListFree(records, Native.DnsFreeRecordList);
                }
            }
        }

        private void Found(string fullName, bool isRemoved)
        {
            lock (gate)
            {
                if (disposed)
                {
                    return;
                }
                if (isRemoved)
                {
                    // Ignore the result of a lookup that is still running.
                    resolutions.Remove(fullName);
                    if (peers.Remove(fullName))
                    {
                        Publish();
                    }
                    return;
                }
                if (!peers.ContainsKey(fullName) && !resolutions.ContainsKey(fullName))
                {
                    var resolution = new Resolution(this, fullName);
                    if (resolution.Started)
                    {
                        resolutions[fullName] = resolution;
                    }
                }
            }
        }

        internal void Resolved(Resolution resolution, Peer? peer)
        {
            lock (gate)
            {
                if (disposed || !resolutions.TryGetValue(resolution.FullName, out var current) || current != resolution)
                {
                    return;
                }
                resolutions.Remove(resolution.FullName);
                if (peer is not null)
                {
                    peers[resolution.FullName] = peer;
                    Publish();
                }
            }
        }

        internal ServiceType ServiceType => serviceType;

        private void Publish() =>
            onChange([.. peers.Values.OrderBy(peer => peer.Name, StringComparer.CurrentCultureIgnoreCase)]);

        public void Dispose()
        {
            Resolution[] running;
            lock (gate)
            {
                if (disposed)
                {
                    return;
                }
                disposed = true;
                running = [.. resolutions.Values];
            }
            // Outside the lock, because cancelling may wait for a callback that needs it.
            foreach (var resolution in running)
            {
                resolution.Cancel();
            }
            _ = Native.DnsServiceBrowseCancel(cancel);
        }

        private void Free()
        {
            Marshal.FreeHGlobal((nint)queryName);
            NativeMemory.Free(request);
            NativeMemory.Free(cancel);
            handle.Free();
        }
    }

    private sealed unsafe class Resolution
    {
        private readonly Browser browser;
        private readonly Native.DNS_SERVICE_RESOLVE_REQUEST* request;
        private readonly Native.DNS_SERVICE_CANCEL* cancel;
        private readonly GCHandle handle;
        // The number of users of the native memory: the callback that has yet to arrive, and
        // Cancel while it runs. The last one to finish frees it.
        private int users = 1;

        public Resolution(Browser browser, string fullName)
        {
            this.browser = browser;
            FullName = fullName;
            handle = GCHandle.Alloc(this);
            cancel = (Native.DNS_SERVICE_CANCEL*)NativeMemory.AllocZeroed((nuint)sizeof(Native.DNS_SERVICE_CANCEL));
            request = (Native.DNS_SERVICE_RESOLVE_REQUEST*)NativeMemory.AllocZeroed((nuint)sizeof(Native.DNS_SERVICE_RESOLVE_REQUEST));
            request->Version = Native.DNS_QUERY_REQUEST_VERSION1;
            request->QueryName = (char*)Marshal.StringToHGlobalUni(fullName);
            request->pResolveCompletionCallback = &OnResolved;
            request->pQueryContext = (void*)GCHandle.ToIntPtr(handle);

            Started = Native.DnsServiceResolve(request, cancel) == Native.DNS_REQUEST_PENDING;
            if (!Started)
            {
                Free();
            }
        }

        public string FullName { get; }

        /// <summary>Whether Windows accepted the request. If not, no callback will arrive.</summary>
        public bool Started { get; }

        public void Cancel()
        {
            int current;
            do
            {
                current = Volatile.Read(ref users);
                if (current == 0)
                {
                    return;
                }
            }
            while (Interlocked.CompareExchange(ref users, current + 1, current) != current);
            _ = Native.DnsServiceResolveCancel(cancel);
            Release();
        }

        private void Release()
        {
            if (Interlocked.Decrement(ref users) == 0)
            {
                Free();
            }
        }

        [UnmanagedCallersOnly]
        private static void OnResolved(uint status, void* context, Native.DNS_SERVICE_INSTANCE* instance)
        {
            if (GCHandle.FromIntPtr((nint)context).Target is not Resolution resolution)
            {
                return;
            }
            Peer? peer = null;
            try
            {
                if (status == 0 && instance is not null)
                {
                    peer = resolution.ReadPeer(instance);
                }
            }
#pragma warning disable CA1031 // An exception must not escape into native code.
            catch (Exception)
#pragma warning restore CA1031
            {
            }
            finally
            {
                if (instance is not null)
                {
                    Native.DnsServiceFreeInstance(instance);
                }
            }
            resolution.browser.Resolved(resolution, peer);
            resolution.Release();
        }

        private Peer? ReadPeer(Native.DNS_SERVICE_INSTANCE* instance)
        {
            var name = DnsNames.InstanceName(FullName, browser.ServiceType);
            if (name is null)
            {
                return null;
            }
            var addresses = new List<IPAddress>();
            if (instance->ip4Address is not null)
            {
                // IP4_ADDRESS is in network byte order, as IPAddress(long) expects on little-endian Windows.
                addresses.Add(new IPAddress(*instance->ip4Address));
            }
            if (instance->ip6Address is not null)
            {
                var address = new IPAddress(new ReadOnlySpan<byte>(instance->ip6Address, 16));
                if (address.IsIPv6LinkLocal)
                {
                    // A link-local address only means something on the network it was found on.
                    address.ScopeId = instance->dwInterfaceIndex;
                }
                addresses.Add(address);
            }
            var txtRecord = new Dictionary<string, string>();
            for (var index = 0; index < instance->dwPropertyCount; index++)
            {
                var key = instance->keys[index];
                var value = instance->values[index];
                if (key is not null)
                {
                    txtRecord[new string(key)] = value is null ? "" : new string(value);
                }
            }
            var hostName = instance->pszHostName is null ? "" : new string(instance->pszHostName).TrimEnd('.');
            return new Peer(name, browser.ServiceType, hostName, instance->wPort, addresses, txtRecord);
        }

        private void Free()
        {
            Marshal.FreeHGlobal((nint)request->QueryName);
            NativeMemory.Free(request);
            NativeMemory.Free(cancel);
            handle.Free();
        }
    }

    /// <summary>Strings copied to native memory and freed together.</summary>
    private sealed unsafe class NativeStrings : IDisposable
    {
        private readonly List<nint> pointers = [];

        public char* Add(string value)
        {
            var pointer = Marshal.StringToHGlobalUni(value);
            pointers.Add(pointer);
            return (char*)pointer;
        }

        public void Dispose()
        {
            foreach (var pointer in pointers)
            {
                Marshal.FreeHGlobal(pointer);
            }
        }
    }
}
