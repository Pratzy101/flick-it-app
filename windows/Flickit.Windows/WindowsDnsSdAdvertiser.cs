using System.Net;
using System.Runtime.InteropServices;
using Flickit.Core;

namespace Flickit.Windows;

/// <summary>
/// Advertises the receiver over Windows' built-in DNS-SD (<c>DnsServiceRegister</c> in <c>dnsapi.dll</c>)
/// as <c>_flickit._tcp.local</c> with TXT keys <c>v</c>, <c>fp</c>, and <c>os=windows</c>.
/// D46: it advertises on the interface given by its index. Index 0 (every adapter) is the
/// local-network scope (D45), the one the app uses. Untested: Windows only.
/// </summary>
/// <remarks>
/// Registration and deregistration are asynchronous: Windows keeps using the request, the service
/// instance and the cancel block until it calls the completion callback. So all three live in native
/// memory that is freed only after the deregistration callback has arrived. If it never arrives (the
/// process is shutting down), they are deliberately leaked rather than freed while Windows may still
/// read them. The callback runs on a Windows thread and must never throw.
/// </remarks>
public sealed class WindowsDnsSdAdvertiser : IDisposable
{
    const uint DnsQueryRequestVersion1 = 1;
    const uint DnsRequestPending = 9506;
    const uint ErrorSuccess = 0;
    static readonly TimeSpan RegisterWait = TimeSpan.FromSeconds(3);
    static readonly TimeSpan DeregisterWait = TimeSpan.FromSeconds(2);

    readonly DnsServiceRegisterComplete callback;
    readonly ManualResetEventSlim registered = new(false);
    readonly ManualResetEventSlim deregistered = new(false);
    readonly Lock gate = new();
    nint instancePtr;
    nint requestPtr;
    nint cancelPtr;
    // Also read and written from the native callback thread.
    volatile uint registrationStatus = ErrorSuccess;
    bool active;
    bool deregistering;
    bool disposed;

    readonly uint interfaceIndex;

    /// <param name="interfaceIndex">The adapter to advertise on; 0 means every adapter.</param>
    public WindowsDnsSdAdvertiser(uint interfaceIndex)
    {
        this.interfaceIndex = interfaceIndex;
        callback = OnComplete;
    }

    public string? ServiceInstanceName { get; private set; }

    /// <summary>
    /// Starts advertising <paramref name="deviceName"/> on <paramref name="port"/> with <paramref name="fingerprint"/>.
    /// Waits briefly for Windows mDNS to confirm registration.
    /// </summary>
    public void Start(string deviceName, int port, string fingerprint)
    {
        ObjectDisposedException.ThrowIf(disposed, this);
        if (!OperatingSystem.IsWindows()) throw new PlatformNotSupportedException("DNS-SD advertiser requires Windows.");
        if (active || requestPtr != nint.Zero) throw new InvalidOperationException("Advertiser is already started.");

        var safeName = SanitizeLabel(deviceName);
        var instanceName = $"{safeName}.{FlickService.Type}.local";
        var hostName = $"{SanitizeLabel(Dns.GetHostName())}.local";
        ServiceInstanceName = instanceName;

        string[] keys = ["v", "fp", "os"];
        string[] values = [ProtocolLimits.ProtocolVersion.ToString(), fingerprint, "windows"];

        instancePtr = DnsServiceConstructInstance(
            instanceName,
            hostName,
            nint.Zero,
            nint.Zero,
            checked((ushort)port),
            0,
            0,
            (uint)keys.Length,
            keys,
            values);

        if (instancePtr == nint.Zero)
        {
            throw new InvalidOperationException("DnsServiceConstructInstance failed.");
        }

        // Native, blittable copies that stay at a fixed address for as long as Windows may use them.
        requestPtr = Marshal.AllocHGlobal(Marshal.SizeOf<DnsServiceRegisterRequest>());
        Marshal.StructureToPtr(new DnsServiceRegisterRequest
        {
            Version = DnsQueryRequestVersion1,
            InterfaceIndex = interfaceIndex,
            ServiceInstance = instancePtr,
            RegisterCompletionCallback = Marshal.GetFunctionPointerForDelegate(callback),
            QueryContext = nint.Zero,
            Credentials = nint.Zero,
            UnicastEnabled = 0,
        }, requestPtr, false);

        cancelPtr = Marshal.AllocHGlobal(Marshal.SizeOf<DnsServiceCancel>());
        Marshal.StructureToPtr(new DnsServiceCancel(), cancelPtr, false);

        var status = DnsServiceRegister(requestPtr, cancelPtr);
        if (status != DnsRequestPending && status != ErrorSuccess)
        {
            // Nothing is pending, so nothing in Windows still points at our memory.
            FreeNative();
            throw new InvalidOperationException($"DnsServiceRegister failed with Win32 status {status}.");
        }

        active = true;
        if (status == DnsRequestPending)
        {
            registered.Wait(RegisterWait);
            if (registrationStatus != ErrorSuccess)
            {
                throw new InvalidOperationException($"DNS-SD registration failed with status {registrationStatus}.");
            }
        }
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;

        var canFree = true;
        if (active && OperatingSystem.IsWindows())
        {
            active = false;
            lock (gate) deregistering = true;
            uint status;
            try
            {
                status = DnsServiceDeRegister(requestPtr, nint.Zero);
            }
            catch
            {
                status = uint.MaxValue; // unknown: Windows may still hold our memory
            }

            if (status == DnsRequestPending || status == uint.MaxValue)
            {
                // Free only once Windows has said it is done with the request.
                canFree = deregistered.Wait(DeregisterWait);
            }
        }

        if (canFree) FreeNative();
        // The wait handles are not disposed: a late callback may still call Set() on them.
    }

    void OnComplete(uint status, nint context, nint returnedInstance)
    {
        try
        {
            // The callback hands us a copy of the instance to free; never our own (still in use).
            if (returnedInstance != nint.Zero && returnedInstance != instancePtr)
            {
                DnsServiceFreeInstance(returnedInstance);
            }

            bool isDeregistration;
            lock (gate) isDeregistration = deregistering;
            if (isDeregistration)
            {
                deregistered.Set();
            }
            else
            {
                registrationStatus = status;
                registered.Set();
            }
        }
        catch
        {
            // An exception escaping into Windows would end the process.
        }
    }

    void FreeNative()
    {
        if (instancePtr != nint.Zero)
        {
            DnsServiceFreeInstance(instancePtr);
            instancePtr = nint.Zero;
        }
        if (requestPtr != nint.Zero)
        {
            Marshal.FreeHGlobal(requestPtr);
            requestPtr = nint.Zero;
        }
        if (cancelPtr != nint.Zero)
        {
            Marshal.FreeHGlobal(cancelPtr);
            cancelPtr = nint.Zero;
        }
    }

    /// <summary>A DNS label: no dots, no control characters, at most 63 UTF-8 bytes.</summary>
    static string SanitizeLabel(string raw)
    {
        var cleaned = new string(raw.Select(c => c == '.' || char.IsControl(c) ? ' ' : c).ToArray()).Trim();
        while (System.Text.Encoding.UTF8.GetByteCount(cleaned) > 63) cleaned = cleaned[..^1].TrimEnd();
        if (cleaned.Length > 0 && char.IsHighSurrogate(cleaned[^1])) cleaned = cleaned[..^1];
        return string.IsNullOrEmpty(cleaned) ? "Flick-it PC" : cleaned;
    }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    delegate void DnsServiceRegisterComplete(uint status, nint queryContext, nint instance);

    /// <summary>DNS_SERVICE_REGISTER_REQUEST. Blittable (BOOL as int) so it can live in native memory.</summary>
    [StructLayout(LayoutKind.Sequential)]
    struct DnsServiceRegisterRequest
    {
        public uint Version;
        public uint InterfaceIndex;
        public nint ServiceInstance;
        public nint RegisterCompletionCallback;
        public nint QueryContext;
        public nint Credentials;
        public int UnicastEnabled;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct DnsServiceCancel
    {
        public nint Reserved;
    }

    [DllImport("dnsapi.dll", CharSet = CharSet.Unicode)]
    static extern nint DnsServiceConstructInstance(
        string serviceName,
        string hostName,
        nint ip4,
        nint ip6,
        ushort port,
        ushort priority,
        ushort weight,
        uint propertiesCount,
        [In] string[] keys,
        [In] string[] values);

    [DllImport("dnsapi.dll")]
    static extern void DnsServiceFreeInstance(nint instance);

    [DllImport("dnsapi.dll")]
    static extern uint DnsServiceRegister(nint request, nint cancel);

    [DllImport("dnsapi.dll")]
    static extern uint DnsServiceDeRegister(nint request, nint cancel);
}
