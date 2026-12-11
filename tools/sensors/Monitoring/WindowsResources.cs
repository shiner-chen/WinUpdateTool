using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;

namespace Adlink.Sensors.Monitoring;

internal sealed record PerformanceSample(long SampledAtMs, bool WarmingUp, double? CpuPct, PhysicalMemory? Memory,
    double? DiskPct, SystemVolume? SystemVolume, NetworkRate? Network);
internal sealed record PhysicalMemory(ulong UsedBytes, ulong TotalBytes);
internal sealed record SystemVolume(string Name, ulong FreeBytes, ulong TotalBytes);
internal sealed record NetworkRate(double ReceiveBps, double SendBps);
internal sealed record NetworkAdapter(string Id, string Name, ulong LinkSpeedBps);
internal sealed record ResourceSample(PerformanceSample Legacy, IReadOnlyList<Reading> Readings, IReadOnlyList<MonitorDevice> Devices, IReadOnlyList<NetworkAdapter> Adapters);

internal sealed partial class WindowsResources(TimeProvider clock) : IDisposable
{
    private readonly PdhQuery counters = new();
    private long? previousAt;
    private Dictionary<Guid, (ulong Receive, ulong Send)>? previousTraffic;

    internal ResourceSample Sample()
    {
        var now = clock.GetTimestamp();
        var elapsed = previousAt is long prior ? clock.GetElapsedTime(prior, now) : TimeSpan.MaxValue;
        var warmingUp = elapsed > TimeSpan.FromSeconds(10);
        var (cpu, disk, engines) = counters.Collect(warmingUp);
        var traffic = NetworkCounters(out var adapters);
        var network = !warmingUp && previousTraffic is not null && traffic is not null
            ? Rate(previousTraffic, traffic, elapsed.TotalSeconds) : null;
        previousAt = now;
        previousTraffic = traffic;

        var stamp = clock.GetUtcNow().ToUnixTimeMilliseconds();
        var memory = Memory();
        var volume = Volume();
        var legacy = new PerformanceSample(stamp, warmingUp, cpu, memory, disk, volume, network);
        var unavailable = warmingUp ? "warming_up" : "unavailable";
        var readings = new List<Reading>
        {
            Measure("cpu_usage", "cpu", cpu, "%", "windows_pdh", unavailable),
            Measure("disk_usage", "system", disk, "%", "windows_pdh", unavailable),
            Measure("memory_usage", "system", memory is null ? null : 100.0 * memory.UsedBytes / memory.TotalBytes, "%", "windows_memory"),
            Measure("memory_used", "system", memory?.UsedBytes, "B", "windows_memory"),
            Measure("network_receive", "system", network?.ReceiveBps, "B/s", "windows_ip_helper", unavailable),
            Measure("network_send", "system", network?.SendBps, "B/s", "windows_ip_helper", unavailable),
        };
        var devices = new List<MonitorDevice> { new("cpu", "cpu", "CPU"), new("system", "system", "Windows") };
        foreach (var (adapter, load) in GpuUsage(engines))
        {
            var id = $"gpu-pdh-{adapter}";
            devices.Add(new(id, "gpu", $"Windows GPU ({adapter})"));
            readings.Add(Measure("gpu_usage", id, load, "%", "windows_gpu_engine"));
        }
        return new(legacy, readings, devices, adapters);

        Reading Measure(string metric, string device, double? value, string unit, string source, string missing = "unavailable") =>
            new(metric, device, value, unit, source, stamp, value is null ? missing : "read");
    }

    internal static NetworkRate? Rate(IReadOnlyDictionary<Guid, (ulong Receive, ulong Send)> previous,
        IReadOnlyDictionary<Guid, (ulong Receive, ulong Send)> current, double seconds)
    {
        if (seconds <= 0) return null;
        double receive = 0, send = 0;
        var comparable = previous.Count == 0 && current.Count == 0;
        foreach (var (id, value) in current)
        {
            if (!previous.TryGetValue(id, out var old) || value.Receive < old.Receive || value.Send < old.Send) continue;
            comparable = true;
            receive += (value.Receive - old.Receive) / seconds;
            send += (value.Send - old.Send) / seconds;
        }
        return comparable ? new(receive, send) : null;
    }

    [GeneratedRegex(@"^pid_\d+_luid_(0x[0-9a-f]+_0x[0-9a-f]+)_phys_(\d+)_eng_(\d+)_engtype_", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex EngineInstance();

    internal static IEnumerable<(string Adapter, double Usage)> GpuUsage(IEnumerable<(string Name, double Value)> counters) =>
        counters.Select(counter => (Match: EngineInstance().Match(counter.Name), counter.Value))
            .Where(counter => counter.Match.Success && double.IsFinite(counter.Value) && counter.Value >= 0)
            .GroupBy(counter => (Adapter: counter.Match.Groups[1].Value.ToLowerInvariant(), Physical: counter.Match.Groups[2].Value))
            .Select(adapter => ($"{adapter.Key.Adapter}_{adapter.Key.Physical}",
                Math.Clamp(adapter.GroupBy(engine => engine.Match.Groups[3].Value).Max(engine => engine.Sum(process => process.Value)), 0, 100)));

    private static PhysicalMemory? Memory()
    {
        var status = new MemoryStatus { Length = (uint)Marshal.SizeOf<MemoryStatus>() };
        return GlobalMemoryStatusEx(ref status) && status.TotalPhysical > 0 && status.AvailablePhysical <= status.TotalPhysical
            ? new(status.TotalPhysical - status.AvailablePhysical, status.TotalPhysical) : null;
    }

    private static SystemVolume? Volume()
    {
        var path = new StringBuilder(260);
        var length = GetWindowsDirectoryW(path, (uint)path.Capacity);
        if (length < 3 || length >= path.Capacity || path[1] != ':' || path[2] != '\\') return null;
        var root = path.ToString(0, 3);
        return GetDiskFreeSpaceExW(root, out var free, out var total, out _) && total > 0 && free <= total
            ? new(root[..2], free, total) : null;
    }

    private static unsafe Dictionary<Guid, (ulong Receive, ulong Send)>? NetworkCounters(out List<NetworkAdapter> adapters)
    {
        adapters = [];
        if (GetIfTable2(out var table) != 0 || table == IntPtr.Zero) return null;
        try
        {
            var count = *(uint*)table;
            var result = new Dictionary<Guid, (ulong, ulong)>();
            var rows = (InterfaceRow*)((byte*)table + Marshal.OffsetOf<InterfaceTable>(nameof(InterfaceTable.FirstRow)).ToInt32());
            for (var index = 0u; index < count; index++)
            {
                ref var row = ref rows[index];
                if (row.OperStatus != 1 || row.Type is 24 or 131) continue;
                result[row.Id] = (row.InOctets, row.OutOctets);
                // Keep legacy traffic totals, and omit filter layers from the link summary.
                if ((row.InterfaceAndOperStatusFlags & 0x02) != 0) continue;
                fixed (char* alias = row.Alias)
                {
                    var length = new ReadOnlySpan<char>(alias, 257).IndexOf('\0');
                    var name = new string(alias, 0, length >= 0 ? length : 257);
                    var speed = Math.Max(row.TransmitLinkSpeed, row.ReceiveLinkSpeed);
                    if (speed == ulong.MaxValue) speed = 0;
                    adapters.Add(new(row.Id.ToString("D"), name, speed));
                }
            }
            return result;
        }
        finally { FreeMibTable(table); }
    }

    public void Dispose() => counters.Dispose();

    [StructLayout(LayoutKind.Sequential)]
    private struct MemoryStatus
    {
        public uint Length, Load;
        public ulong TotalPhysical, AvailablePhysical, TotalPageFile, AvailablePageFile, TotalVirtual, AvailableVirtual, AvailableExtendedVirtual;
    }

    [StructLayout(LayoutKind.Sequential)]
    private unsafe struct InterfaceRow
    {
        public ulong Luid;
        public uint Index;
        public Guid Id;
        public fixed char Alias[257];
        public fixed char Description[257];
        public uint PhysicalAddressLength;
        public fixed byte PhysicalAddress[32];
        public fixed byte PermanentPhysicalAddress[32];
        public uint Mtu, Type, TunnelType, MediaType, PhysicalMediumType, AccessType, DirectionType;
        public byte InterfaceAndOperStatusFlags;
        public uint OperStatus, AdminStatus, MediaConnectState;
        public Guid NetworkGuid;
        public uint ConnectionType;
        public ulong TransmitLinkSpeed, ReceiveLinkSpeed, InOctets, InUcastPkts, InNUcastPkts, InDiscards, InErrors,
            InUnknownProtos, InUcastOctets, InMulticastOctets, InBroadcastOctets, OutOctets, OutUcastPkts, OutNUcastPkts,
            OutDiscards, OutErrors, OutUcastOctets, OutMulticastOctets, OutBroadcastOctets, OutQLen;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct InterfaceTable
    {
        public uint Count;
        public InterfaceRow FirstRow;
    }

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GlobalMemoryStatusEx(ref MemoryStatus status);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    private static extern uint GetWindowsDirectoryW(StringBuilder buffer, uint size);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetDiskFreeSpaceExW(string root, out ulong availableBytes, out ulong totalBytes, out ulong totalFreeBytes);

    [DllImport("iphlpapi.dll", ExactSpelling = true)]
    private static extern uint GetIfTable2(out IntPtr table);

    [DllImport("iphlpapi.dll", ExactSpelling = true)]
    private static extern void FreeMibTable(IntPtr table);

    private sealed class PdhQuery : IDisposable
    {
        private const uint DoubleFormat = 0x200;
        private const uint MoreData = 0x800007D2;
        private readonly IntPtr query, cpu, disk, gpu;

        internal PdhQuery()
        {
            if (PdhOpenQueryW(null, UIntPtr.Zero, out query) != 0) return;
            cpu = Add(@"\Processor Information(_Total)\% Processor Time");
            if (cpu == IntPtr.Zero) cpu = Add(@"\Processor(_Total)\% Processor Time");
            disk = Add(@"\PhysicalDisk(_Total)\% Idle Time");
            gpu = Add(@"\GPU Engine(*)\Utilization Percentage");
        }

        private IntPtr Add(string path) => PdhAddEnglishCounterW(query, path, UIntPtr.Zero, out var counter) == 0 ? counter : IntPtr.Zero;

        internal (double? Cpu, double? Disk, IReadOnlyList<(string Name, double Value)> Gpu) Collect(bool warmingUp)
        {
            if (query == IntPtr.Zero || PdhCollectQueryData(query) != 0 || warmingUp) return (null, null, []);
            var idle = Read(disk);
            return (Read(cpu), idle is null ? null : 100.0 - idle, ReadEngines());
        }

        private static double? Read(IntPtr handle) => handle != IntPtr.Zero &&
            PdhGetFormattedCounterValue(handle, DoubleFormat, IntPtr.Zero, out var value) == 0 && Valid(value)
            ? Math.Clamp(value.Value, 0, 100) : null;

        private IReadOnlyList<(string Name, double Value)> ReadEngines()
        {
            uint size = 0;
            if (gpu == IntPtr.Zero || PdhGetFormattedCounterArrayW(gpu, DoubleFormat, ref size, out _, IntPtr.Zero) != MoreData || size > 4_194_304)
                return [];
            var buffer = Marshal.AllocHGlobal(checked((int)size));
            try
            {
                if (PdhGetFormattedCounterArrayW(gpu, DoubleFormat, ref size, out var count, buffer) != 0) return [];
                var stride = Marshal.SizeOf<FormattedItem>();
                var items = new List<(string, double)>();
                for (var index = 0; index < count; index++)
                {
                    var item = Marshal.PtrToStructure<FormattedItem>(IntPtr.Add(buffer, checked(index * stride)));
                    if (Valid(item.Sample) && Marshal.PtrToStringUni(item.Name) is { } name)
                        items.Add((name, item.Sample.Value));
                }
                return items;
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }

        private static bool Valid(FormattedValue value) => value.Status is 0 or 1 && double.IsFinite(value.Value);

        public void Dispose()
        {
            if (query != IntPtr.Zero) PdhCloseQuery(query);
        }

        [StructLayout(LayoutKind.Explicit, Size = 16)]
        private struct FormattedValue
        {
            [FieldOffset(0)] public uint Status;
            [FieldOffset(8)] public double Value;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct FormattedItem
        {
            public IntPtr Name;
            public FormattedValue Sample;
        }

        [DllImport("pdh.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint PdhOpenQueryW(string? source, UIntPtr userData, out IntPtr query);
        [DllImport("pdh.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint PdhAddEnglishCounterW(IntPtr query, string path, UIntPtr userData, out IntPtr counter);
        [DllImport("pdh.dll", ExactSpelling = true)]
        private static extern uint PdhCollectQueryData(IntPtr query);
        [DllImport("pdh.dll", ExactSpelling = true)]
        private static extern uint PdhGetFormattedCounterValue(IntPtr counter, uint format, IntPtr type, out FormattedValue value);
        [DllImport("pdh.dll", ExactSpelling = true)]
        private static extern uint PdhGetFormattedCounterArrayW(IntPtr counter, uint format, ref uint size, out uint count, IntPtr buffer);
        [DllImport("pdh.dll", ExactSpelling = true)]
        private static extern uint PdhCloseQuery(IntPtr query);
    }
}
