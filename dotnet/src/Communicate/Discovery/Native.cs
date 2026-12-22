using System.Runtime.InteropServices;
using System.Runtime.Versioning;

namespace Communicate.Discovery;

/// <summary>
/// Declarations from windns.h for the DNS-SD functions in dnsapi.dll. The struct layouts
/// follow the documentation on Microsoft Learn.
/// </summary>
[SupportedOSPlatform("windows10.0")]
internal static unsafe partial class Native
{
    private const string DnsApi = "dnsapi.dll";

    public const uint DNS_QUERY_REQUEST_VERSION1 = 1;
    public const int DNS_REQUEST_PENDING = 9506;
    public const uint ERROR_CANCELLED = 1223;
    public const ushort DNS_TYPE_A = 1;
    public const ushort DNS_TYPE_PTR = 12;
    public const ushort DNS_TYPE_TEXT = 16;
    public const ushort DNS_TYPE_AAAA = 28;
    public const ushort DNS_TYPE_SRV = 33;
    public const int DnsFreeRecordList = 1;

    [StructLayout(LayoutKind.Sequential)]
    public struct DNS_SERVICE_INSTANCE
    {
        public char* pszInstanceName;
        public char* pszHostName;
        public uint* ip4Address;
        public byte* ip6Address;
        public ushort wPort;
        public ushort wPriority;
        public ushort wWeight;
        public uint dwPropertyCount;
        public char** keys;
        public char** values;
        public uint dwInterfaceIndex;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct DNS_SERVICE_REGISTER_REQUEST
    {
        public uint Version;
        public uint InterfaceIndex;
        public DNS_SERVICE_INSTANCE* pServiceInstance;
        public delegate* unmanaged<uint, void*, DNS_SERVICE_INSTANCE*, void> pRegisterCompletionCallback;
        public void* pQueryContext;
        public nint hCredentials;
        public int unicastEnabled;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct DNS_SERVICE_BROWSE_REQUEST
    {
        public uint Version;
        public uint InterfaceIndex;
        public char* QueryName;
        public delegate* unmanaged<uint, void*, DNS_RECORD*, void> pBrowseCallback;
        public void* pQueryContext;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct DNS_SERVICE_RESOLVE_REQUEST
    {
        public uint Version;
        public uint InterfaceIndex;
        public char* QueryName;
        public delegate* unmanaged<uint, void*, DNS_SERVICE_INSTANCE*, void> pResolveCompletionCallback;
        public void* pQueryContext;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct DNS_SERVICE_CANCEL
    {
        public void* reserved;
    }

    /// <summary>
    /// DNS_RECORDW, with only the PTR member of the data union. The data of other types starts at
    /// the same place, which is the address of <see cref="pNameHost"/>.
    /// </summary>
    [StructLayout(LayoutKind.Sequential)]
    public struct DNS_RECORD
    {
        public DNS_RECORD* pNext;
        public char* pName;
        public ushort wType;
        public ushort wDataLength;
        public uint Flags;
        public uint dwTtl;
        public uint dwReserved;
        public char* pNameHost;

        public readonly bool HasName(string name) =>
            pName is not null && string.Equals(new string(pName).TrimEnd('.'), name.TrimEnd('.'), StringComparison.OrdinalIgnoreCase);
    }

    /// <summary>The first current record in a list with a type and name, or <see langword="null"/>.</summary>
    public static DNS_RECORD* Find(DNS_RECORD* records, ushort type, string name)
    {
        for (var record = records; record is not null; record = record->pNext)
        {
            if (record->wType == type && record->dwTtl > 0 && record->HasName(name))
            {
                return record;
            }
        }
        return null;
    }

    /// <summary>The data of a DNS_TYPE_SRV record.</summary>
    [StructLayout(LayoutKind.Sequential)]
    public struct DNS_SRV_DATA
    {
        public char* pNameTarget;
        public ushort wPriority;
        public ushort wWeight;
        public ushort wPort;
        public ushort Pad;
    }

    /// <summary>The data of a DNS_TYPE_TEXT record. The array has <see cref="dwStringCount"/> strings.</summary>
    [StructLayout(LayoutKind.Sequential)]
    public struct DNS_TXT_DATA
    {
        public uint dwStringCount;
        public char* pStringArray;
    }

    [LibraryImport(DnsApi, SetLastError = true)]
    public static partial DNS_SERVICE_INSTANCE* DnsServiceConstructInstance(
        char* pServiceName, char* pHostName, uint* pIp4, byte* pIp6,
        ushort wPort, ushort wPriority, ushort wWeight, uint dwPropertiesCount, char** keys, char** values);

    [LibraryImport(DnsApi)]
    public static partial void DnsServiceFreeInstance(DNS_SERVICE_INSTANCE* pInstance);

    [LibraryImport(DnsApi)]
    public static partial uint DnsServiceRegister(DNS_SERVICE_REGISTER_REQUEST* pRequest, DNS_SERVICE_CANCEL* pCancel);

    [LibraryImport(DnsApi)]
    public static partial uint DnsServiceDeRegister(DNS_SERVICE_REGISTER_REQUEST* pRequest, DNS_SERVICE_CANCEL* pCancel);

    [LibraryImport(DnsApi)]
    public static partial int DnsServiceBrowse(DNS_SERVICE_BROWSE_REQUEST* pRequest, DNS_SERVICE_CANCEL* pCancel);

    [LibraryImport(DnsApi)]
    public static partial int DnsServiceBrowseCancel(DNS_SERVICE_CANCEL* pCancelHandle);

    [LibraryImport(DnsApi)]
    public static partial int DnsServiceResolve(DNS_SERVICE_RESOLVE_REQUEST* pRequest, DNS_SERVICE_CANCEL* pCancel);

    [LibraryImport(DnsApi)]
    public static partial int DnsServiceResolveCancel(DNS_SERVICE_CANCEL* pCancelHandle);

    [LibraryImport(DnsApi)]
    public static partial void DnsRecordListFree(DNS_RECORD* pRecordList, int freeType);
}
