using System.Text.Json.Nodes;
using Adlink.Sensors.Monitoring;

internal static class SourceChecks
{
    internal static void Run()
    {
        Check(HardwareSensors.CoreNumber("CPU Core #1") == 1, "Intel core temperature and VID share a physical core number.");
        Check(HardwareSensors.CoreNumber("Core #12") == 12, "Core numbers are parsed without a CPU prefix.");
        Check(HardwareSensors.CoreNumber("CPU Core #1 Distance to TjMax") is null, "Distance to TjMax is distinct from temperature.");
        Check(HardwareSensors.CoreNumber("Core Max") is null && HardwareSensors.CoreNumber("CPU Package") is null,
            "Aggregate temperatures are excluded from per-core readings.");
        var stable = Guid.NewGuid();
        var reset = Guid.NewGuid();
        var missing = Guid.NewGuid();
        var started = Guid.NewGuid();
        var previous = new Dictionary<Guid, (ulong, ulong)> { [stable] = (1000, 3000), [reset] = (1000, 2000), [missing] = (1000, 1000) };
        var current = new Dictionary<Guid, (ulong, ulong)> { [stable] = (3000, 7000), [reset] = (30, 40), [started] = (7000, 8000) };
        Check(WindowsResources.Rate(previous, current, 2) == new NetworkRate(1000, 2000), "Network counters ignore reset, missing and new adapters.");
        Check(WindowsResources.Rate(previous, new Dictionary<Guid, (ulong, ulong)> { [started] = (100, 200) }, 2) is null, "No comparable interfaces yield an unavailable rate.");
        var load = WindowsResources.GpuUsage(
        [
            ("pid_100_luid_0x00000000_0x00000001_phys_0_eng_0_engtype_3D", 25),
            ("pid_200_luid_0x00000000_0x00000001_phys_0_eng_0_engtype_3D", 30),
            ("pid_100_luid_0x00000000_0x00000001_phys_0_eng_1_engtype_Copy", 40),
            ("pid_100_luid_0x00000000_0x00000001_phys_1_eng_0_engtype_3D", 0),
            ("pid_100_luid_0x00000000_0x00000002_phys_0_eng_0_engtype_3D", 66),
        ]).ToDictionary(device => device.Adapter, device => device.Usage);
        Check(load.Count == 3 && load["0x00000000_0x00000001_0"] == 55 && load["0x00000000_0x00000001_1"] == 0 &&
            load["0x00000000_0x00000002_0"] == 66, "The busiest engine is computed per GPU and physical node, preserving zero.");

        var namedGpu = new MonitorDevice("intel", "gpu", "Intel UHD") { AdapterLuid = "0x00000000_0x00000001" };
        var remoteGpu = new MonitorDevice("remote", "gpu", "Other GPU");
        Reading loadA = new("gpu_usage", "gpu-pdh-0x00000000_0x00000001_0", 97, "%", "windows_gpu_engine", 10, "read");
        Reading loadB = loadA with { DeviceId = "gpu-pdh-0x00000000_0x00000002_0", Value = 0 };
        Reading missingNative = loadA with { DeviceId = "intel", Value = null, Status = "unavailable", Source = "libre_hardware_monitor" };
        var merged = GpuUtilization.Merge([missingNative, loadA, loadB], [namedGpu, remoteGpu]);
        Check(merged.Single(reading => reading.DeviceId == "intel").Value == 97, "Windows GPU utilization fills the matching named adapter.");
        Check(merged.Single(reading => reading.DeviceId == loadB.DeviceId).Value == 0 && !merged.Any(reading => reading.DeviceId == "remote"),
            "An unmatched adapter remains separate and measured zero is retained.");
        var unmatched = GpuUtilization.Merge([missingNative, loadB], [namedGpu]);
        Check(unmatched.Single(reading => reading.DeviceId == "intel").Status == "unavailable", "Other adapter readings never fill a missing GPU.");

        var disk = JsonNode.Parse("""{"bus_type":"NVMe","metrics":{"critical_warning":{"value":0,"source":"NVMe SMART"}}}""")!.AsObject();
        var smart = JsonNode.Parse("""
            {"smartctl":{"exit_status":4},"device":{"protocol":"NVMe"},"temperature":{"current":0},
              "nvme_smart_health_information_log":{"critical_warning":4,"data_units_read":9007199254740992,
                 "data_units_read_s":"4722366482869645213696","media_errors_s":"9007199254740993"}}
            """);
        Check(StorageDetails.MergeSmart(disk, smart) == "read", "Partial smartctl telemetry is readable.");
        var metrics = disk["metrics"]!;
        Check(metrics["temperature_c"]!["value"]!.GetValue<double>() == 0, "A measured zero temperature is preserved.");
        Check(metrics["critical_warning"]!["value"]!.GetValue<double>() == 4, "A reported nonzero warning supersedes an older zero.");
        Check(metrics["bytes_read"]!["value"]!.GetValue<string>() == "2417851639229258349412352000", "NVMe data units retain exact 128-bit precision through unit conversion.");
        Check(metrics["media_errors"]!["value"]!.GetValue<string>() == "9007199254740993", "SMART big counts remain decimal strings.");
        var standby = JsonNode.Parse("""{"smartctl":{"exit_status":0,"messages":[{"string":"Device is in STANDBY mode, exit(0)"}]}}""");
        var denied = JsonNode.Parse("""{"smartctl":{"exit_status":2,"messages":[{"string":"Access is denied"}]}}""");
        Check(StorageDetails.MergeSmart(disk, standby) == "standby", "Drive standby is preserved independently of the smartctl exit code.");
        Check(StorageDetails.MergeSmart(disk, denied) == "denied", "Missing rights are reported separately.");
        Console.WriteLine("Network rate, GPU Engine and SMART fixtures passed.");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }
}
