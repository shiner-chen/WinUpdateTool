using System.Globalization;
using System.Runtime.InteropServices;
using LibreHardwareMonitor.Hardware;

namespace Adlink.Sensors.Monitoring;

internal sealed record HardwareSample(IReadOnlyList<Reading> Readings, IReadOnlyList<MonitorDevice> Devices);

internal sealed class HardwareSensors : IDisposable
{
    private Computer? computer;
    private readonly TimeProvider clock;

    internal HardwareSensors(TimeProvider clock) => this.clock = clock;
    internal static bool IsSupported => OperatingSystem.IsWindows() && RuntimeInformation.ProcessArchitecture is Architecture.X86 or Architecture.X64;

    internal HardwareSample Sample()
    {
        var stamp = clock.GetUtcNow().ToUnixTimeMilliseconds();
        if (!IsSupported) return Missing(stamp, "unavailable");
        try
        {
            using var access = new HardwareAccess(TimeSpan.FromMilliseconds(200));
            if (!access.Acquired) return Missing(stamp, "timeout");
            computer ??= Open();
            var devices = new List<MonitorDevice>();
            var readings = new List<Reading>();
            var firstCpu = true;
            foreach (var device in computer.Hardware)
            {
                try { Update(device); }
                catch (Exception exception)
                {
                    Console.Error.WriteLine($"Hardware device sample: {exception.Message}");
                    continue;
                }
                var id = device.Identifier.ToString();
                switch (device.HardwareType)
                {
                    case HardwareType.Cpu:
                        var cpuId = firstCpu ? "cpu" : id;
                        firstCpu = false;
                        devices.Add(new(cpuId, "cpu", device.Name));
                        readings.AddRange(Cpu(device.Sensors, cpuId, stamp));
                        AddCpuCoreReadings(device, cpuId, stamp, readings, devices);
                        break;
                    case HardwareType.Memory:
                        if (id.StartsWith("/memory/dimm/", StringComparison.Ordinal))
                        {
                            var temperature = device.Sensors.FirstOrDefault(sensor => sensor.SensorType == SensorType.Temperature &&
                                sensor.Name.StartsWith("DIMM #", StringComparison.OrdinalIgnoreCase));
                            devices.Add(new(id, "dimm", device.Name));
                            readings.Add(Read("dimm_temperature", id, "°C", stamp, temperature is null ? null : Value(temperature)));
                        }
                        break;
                    case HardwareType.GpuNvidia:
                    case HardwareType.GpuAmd:
                    case HardwareType.GpuIntel:
                        devices.Add(new(id, "gpu", device.Name) { AdapterLuid = GpuUtilization.AdapterLuid(id) });
                        readings.AddRange(Gpu(device.Sensors, device.HardwareType, id, stamp));
                        break;
                    case HardwareType.Motherboard:
                        var sensors = FlattenSensors(device).ToArray();
                        readings.Add(Read("cpu_fan", "cpu", "RPM", stamp, Best(sensors, SensorType.Fan, "CPU Fan", "CPU FAN1", "CPU Fan Speed", "CPU")));
                        readings.Add(Read("vrm_temperature", "cpu", "°C", stamp,
                            Best(sensors, SensorType.Temperature, "CPU VRM", "CPU VRM Temperature", "VRM MOS", "VRM", "VRM Temperature", "MOS")));
                        break;
                }
            }
            var missing = Missing(stamp, "unavailable");
            foreach (var reading in missing.Readings)
            {
                if (!readings.Any(found => found.MetricId == reading.MetricId && found.DeviceId == reading.DeviceId)) readings.Add(reading);
            }
            return new(readings, devices);
        }
        catch (UnauthorizedAccessException) { return Missing(stamp, "denied"); }
        catch (Exception exception)
        {
            Console.Error.WriteLine($"Hardware sensor sample: {exception.Message}");
            return Missing(stamp, "failed");
        }
    }

    private static Computer Open()
    {
        var instance = new Computer { IsCpuEnabled = true, IsGpuEnabled = true, IsMotherboardEnabled = true, IsControllerEnabled = true, IsMemoryEnabled = true };
        try { instance.Open(); }
        catch { instance.Close(); throw; }
        return instance;
    }

    private static void Update(IHardware device)
    {
        device.Update();
        foreach (var child in device.SubHardware) Update(child);
    }

    private static IEnumerable<ISensor> FlattenSensors(IHardware device) => device.Sensors.Concat(device.SubHardware.SelectMany(FlattenSensors));

    internal static int? CoreNumber(string name)
    {
        if (name.StartsWith("CPU ", StringComparison.OrdinalIgnoreCase)) name = name[4..];
        const string prefix = "Core #";
        return name.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) &&
            int.TryParse(name.AsSpan(prefix.Length), NumberStyles.None, CultureInfo.InvariantCulture, out var number)
            ? number : null;
    }

    private static void AddCpuCoreReadings(IHardware cpu, string id, long stamp, List<Reading> readings, List<MonitorDevice> devices)
    {
        bool intel = cpu.Identifier.ToString().StartsWith("/intelcpu/", StringComparison.Ordinal);
        var coreSensors = cpu.Sensors
            .Where(sensor => sensor.SensorType == SensorType.Temperature || (intel && sensor.SensorType == SensorType.Voltage))
            .Select(sensor => (Sensor: sensor, Number: CoreNumber(sensor.Name)))
            .Where(entry => entry.Number.HasValue)
            .GroupBy(entry => entry.Number!.Value)
            .OrderBy(group => group.Key);
        foreach (var core in coreSensors)
        {
            string coreId = $"{id}/core/{core.Key}";
            devices.Add(new(coreId, "cpu_core", $"{cpu.Name} · Core #{core.Key}"));
            foreach (var group in core.GroupBy(entry => entry.Sensor.SensorType))
            {
                bool temperature = group.Key == SensorType.Temperature;
                var value = group.Select(entry => Value(entry.Sensor)).OfType<double>().FirstOrDefault(double.NaN);
                readings.Add(Read(temperature ? "cpu_core_temperature" : "cpu_core_vid", coreId,
                    temperature ? "°C" : "V", stamp, double.IsFinite(value) ? value : null));
            }
        }
    }

    private static IEnumerable<Reading> Cpu(ISensor[] sensors, string id, long stamp)
    {
        yield return Read("cpu_temperature", id, "°C", stamp, Best(sensors, SensorType.Temperature,
            "CPU Package", "Core (Tctl/Tdie)", "CPU (Tctl/Tdie)", "CPU (Tctl)", "CPU (Tdie)", "CPU Tctl", "CPU Tdie", "Core (Tctl)", "Core (Tdie)"));
        yield return Read("cpu_power", id, "W", stamp, Best(sensors, SensorType.Power, "CPU Package", "Package", "CPU PPT"));
        var effective = sensors.Where(sensor => sensor.SensorType == SensorType.Clock &&
            sensor.Name.Contains("Effective", StringComparison.OrdinalIgnoreCase) && Value(sensor) is >= 0).Select(sensor => Value(sensor)!.Value).ToArray();
        var frequency = effective.Length > 0 ? effective.Average() : Best(sensors, SensorType.Clock, "CPU Core Average", "Core Average", "CPU Clock");
        if (frequency is null)
        {
            var coreClocks = sensors.Where(sensor => sensor.SensorType == SensorType.Clock &&
                (sensor.Name.StartsWith("CPU Core #", StringComparison.OrdinalIgnoreCase) || sensor.Name.StartsWith("Core #", StringComparison.OrdinalIgnoreCase)))
                .Select(Value).OfType<double>().Where(value => value >= 0).ToArray();
            if (coreClocks.Length > 0) frequency = coreClocks.Average();
        }
        yield return Read("cpu_frequency", id, "MHz", stamp, frequency);
    }

    private static IEnumerable<Reading> Gpu(ISensor[] sensors, HardwareType type, string id, long stamp)
    {
        yield return Read("gpu_temperature", id, "°C", stamp, Best(sensors, SensorType.Temperature, "GPU Core", "GPU Temperature", "GPU Edge"));
        yield return Read("gpu_hotspot", id, "°C", stamp, Best(sensors, SensorType.Temperature, "GPU Hot Spot", "GPU Hotspot", "GPU Junction"));
        var junction = Best(sensors, SensorType.Temperature, "GPU Memory Junction", "GPU Memory Junction Temperature");
        if (type == HardwareType.GpuNvidia) junction ??= Best(sensors, SensorType.Temperature, "GPU Memory");
        yield return Read("gpu_memory_temperature", id, "°C", stamp, junction);
        yield return Read("gpu_usage", id, "%", stamp, Best(sensors, SensorType.Load, "GPU Core", "GPU D3D 3D", "GPU 3D"));
        yield return Read("gpu_power", id, "W", stamp, Best(sensors, SensorType.Power, "GPU Package", "GPU Board Power", "GPU Power", "GPU ASIC"));
        yield return Read("gpu_frequency", id, "MHz", stamp, Best(sensors, SensorType.Clock, "GPU Core", "GPU Clock"));
        yield return Read("gpu_fan", id, "RPM", stamp, Best(sensors, SensorType.Fan, "GPU Fan", "GPU Fan 1"));
        var used = Best(sensors, SensorType.SmallData, "GPU Memory Used", "GPU Dedicated Memory Used", "D3D Dedicated Memory Used");
        var total = Best(sensors, SensorType.SmallData, "GPU Memory Total", "GPU Dedicated Memory Total", "D3D Dedicated Memory Total");
        yield return Read("gpu_memory_used", id, "B", stamp, used * 1048576);
        yield return Read("gpu_memory_usage", id, "%", stamp, total is > 0 ? used / total * 100 : null);
    }

    private static double? Best(ISensor[] sensors, SensorType type, params string[] names)
    {
        foreach (var name in names)
        {
            foreach (var sensor in sensors)
                if (sensor.SensorType == type && sensor.Name.Equals(name, StringComparison.OrdinalIgnoreCase) && Value(sensor) is { } value)
                    return value;
        }
        return null;
    }

    private static double? Value(ISensor sensor) => sensor.Value is float value && float.IsFinite(value) ? value : null;

    private static Reading Read(string metric, string id, string unit, long stamp, double? value, string unavailable = "unavailable")
    {
        if (value is double number && (unit == "°C" ? number is < -40 or > 200 : number < 0)) value = null;
        return new(metric, id, value, unit, "libre_hardware_monitor", stamp, value is null ? unavailable : "read");
    }

    internal static HardwareSample Missing(long stamp, string status) => new(
    [
        Read("cpu_temperature", "cpu", "°C", stamp, null, status), Read("cpu_power", "cpu", "W", stamp, null, status),
        Read("cpu_frequency", "cpu", "MHz", stamp, null, status), Read("cpu_fan", "cpu", "RPM", stamp, null, status),
        Read("vrm_temperature", "cpu", "°C", stamp, null, status),
    ], []);

    public void Dispose()
    {
        if (computer is null) return;
        using var access = new HardwareAccess(TimeSpan.FromSeconds(6));
        if (access.Acquired) computer.Close();
    }
}

internal sealed class HardwareAccess : IDisposable
{
    private readonly Mutex mutex = new(false, @"Local\ADLINK-MaintenanceTool-LibreHardwareMonitor");
    internal bool Acquired { get; }

    internal HardwareAccess(TimeSpan timeout)
    {
        try { Acquired = mutex.WaitOne(timeout); }
        catch (AbandonedMutexException) { Acquired = true; }
    }

    public void Dispose()
    {
        if (Acquired) mutex.ReleaseMutex();
        mutex.Dispose();
    }
}
