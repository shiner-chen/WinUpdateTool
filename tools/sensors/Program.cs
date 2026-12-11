using System.Runtime.InteropServices;
using System.Text.Json;
using LibreHardwareMonitor.Hardware;
using Adlink.Sensors.Monitoring;

if (args is ["monitor"]) return await Protocol.RunAsync();
if (args is ["storage-health"]) return await StorageDetails.RunHealthAsync();

if (args is not ["sample-cpu"] && args is not ["read"])
{
    Console.Error.WriteLine("Usage: adlink-sensors read|sample-cpu|monitor|storage-health");
    return 2;
}

using var hardwareAccess = new HardwareAccess(TimeSpan.FromSeconds(7));
if (!hardwareAccess.Acquired)
{
    Console.Error.WriteLine("Timed out waiting for the hardware sampler.");
    return 1;
}

var computer = new Computer { IsCpuEnabled = true };
try
{
    computer.Open();
    var samples = new List<float>();
    var loads = new List<double>();
    var previous = ReadCpuTimes();
    string? sensorName = null;
    var sampleCount = args[0] == "sample-cpu" ? 5 : 1;
    for (var tick = 0; tick < sampleCount; tick++)
    {
        if (sampleCount > 1) Thread.Sleep(1000);
        var current = ReadCpuTimes();
        double? load = null;
        if (previous is { } before && current is { } now && now.Total > before.Total && now.Idle >= before.Idle)
        {
            var total = now.Total - before.Total;
            var idle = Math.Min(now.Idle - before.Idle, total);
            load = 100.0 * (total - idle) / total;
        }
        previous = current;
        foreach (var cpu in computer.Hardware) cpu.Update();
        var sensor = computer.Hardware
            .Where(device => device.HardwareType == HardwareType.Cpu)
            .SelectMany(device => device.Sensors)
            .Where(sensor => sensor.SensorType == SensorType.Temperature && sensor.Value is >= -20 and <= 125)
            .OrderBy(sensor => Rank(sensor.Name))
            .ThenByDescending(sensor => sensor.Value)
            .FirstOrDefault(sensor => Rank(sensor.Name) < 3);
        if (sensor?.Value is float value)
        {
            if (sampleCount > 1 && load is null) continue;
            if (sensorName != sensor.Name)
            {
                samples.Clear();
                loads.Clear();
            }
            if (load is double percent) loads.Add(percent);
            samples.Add(value);
            sensorName = sensor.Name;
        }
    }
    Console.WriteLine(JsonSerializer.Serialize(new { version = 1, sensor = sensorName, units = "C", temperatures = samples, loads }));
    return 0;
}
catch (Exception error)
{
    Console.Error.WriteLine(error.Message);
    return 1;
}
finally { computer.Close(); }

static int Rank(string name) => name.Contains("Package", StringComparison.OrdinalIgnoreCase) ? 0 :
    name.Contains("Tctl", StringComparison.OrdinalIgnoreCase) || name.Contains("Tdie", StringComparison.OrdinalIgnoreCase) ? 1 :
    name.Contains("Core", StringComparison.OrdinalIgnoreCase) ? 2 : 3;

static (ulong Idle, ulong Total)? ReadCpuTimes()
{
    return GetSystemTimes(out ulong idle, out ulong kernel, out ulong user) ? (idle, kernel + user) : null;
}

[DllImport("kernel32.dll", ExactSpelling = true)]
[return: MarshalAs(UnmanagedType.Bool)]
static extern bool GetSystemTimes(out ulong idleTime, out ulong kernelTime, out ulong userTime);
