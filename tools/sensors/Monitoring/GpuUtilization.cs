using System.Runtime.InteropServices;

namespace Adlink.Sensors.Monitoring;

internal static class GpuUtilization
{
    private const string WindowsPrefix = "gpu-pdh-";

    internal static IEnumerable<Reading> Merge(IEnumerable<Reading> samples, IReadOnlyList<MonitorDevice> hardware)
    {
        var readings = samples.ToArray();
        var adapters = hardware.Where(device => device.Kind == "gpu" && device.AdapterLuid is not null)
            .GroupBy(device => device.AdapterLuid!, StringComparer.OrdinalIgnoreCase);
        var mapped = new Dictionary<string, Reading>(StringComparer.Ordinal);
        foreach (var adapter in adapters)
        {
            if (adapter.Count() != 1) continue;
            var device = adapter.Single();
            var reading = readings.Where(sample => sample.MetricId == "gpu_usage" && sample.Source == "windows_gpu_engine" &&
                    sample.DeviceId.StartsWith($"{WindowsPrefix}{adapter.Key}_", StringComparison.OrdinalIgnoreCase) &&
                    sample.Status == "read" && sample.Value is not null)
                .MaxBy(sample => sample.Value);
            if (reading is not null) mapped.Add(device.Id, reading with { DeviceId = device.Id });
        }
        return readings.Where(sample => sample.MetricId != "gpu_usage" || !mapped.ContainsKey(sample.DeviceId)).Concat(mapped.Values);
    }

    internal static unsafe string? AdapterLuid(string hardwareId)
    {
        if (!OperatingSystem.IsWindows()) return null;
        string path = Uri.UnescapeDataString(hardwareId[(hardwareId.LastIndexOf('/') + 1)..]);
        if (!path.StartsWith(@"\\?\PCI#", StringComparison.OrdinalIgnoreCase)) return null;
        fixed (char* name = path)
        {
            var request = new OpenAdapter { DeviceName = name };
            if (D3DKMTOpenAdapterFromDeviceName(ref request) != 0) return null;
            D3DKMTCloseAdapter(ref request.Handle);
            return $"0x{request.LuidHigh:x8}_0x{request.LuidLow:x8}";
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private unsafe struct OpenAdapter
    {
        public char* DeviceName;
        public uint Handle;
        public uint LuidLow;
        public int LuidHigh;
    }

    [DllImport("gdi32.dll", ExactSpelling = true)]
    private static extern int D3DKMTOpenAdapterFromDeviceName(ref OpenAdapter adapter);

    [DllImport("gdi32.dll", ExactSpelling = true)]
    private static extern int D3DKMTCloseAdapter(ref uint handle);
}
