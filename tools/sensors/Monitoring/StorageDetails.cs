using System.Buffers.Binary;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json.Nodes;
using Microsoft.Win32.SafeHandles;

namespace Adlink.Sensors.Monitoring;

internal sealed class StorageDetails(string root, TimeProvider clock, CancellationToken stop, bool fullHealth = false) : IDisposable
{
    private static readonly TimeSpan Interval = TimeSpan.FromSeconds(60);
    private readonly object gate = new();
    private readonly string script = Path.Combine(root, "scripts", "system", "monitor.ps1");
    private readonly string smartDirectory = Path.Combine(root, "tools", "smartmontools");
    private long? lastStarted;
    private long? sampledAtMs;
    private Task? pending;
    private JsonObject? data;
    private string? failure;

    internal bool Available => File.Exists(script);

    internal static async Task<int> RunHealthAsync()
    {
        var root = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "..", ".."));
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(23));
        using var storage = new StorageDetails(root, TimeProvider.System, deadline.Token, fullHealth: true);
        try
        {
            var snapshot = await storage.Get(wait: true).WaitAsync(deadline.Token);
            Console.OutputEncoding = new UTF8Encoding(false);
            Console.WriteLine(snapshot?.ToJsonString());
            return snapshot is null ? 1 : 0;
        }
        catch (OperationCanceledException) { return 3; }
        catch (InvalidOperationException error)
        {
            Console.Error.WriteLine(error.Message);
            return 1;
        }
    }

    internal void Schedule(bool force = false)
    {
        lock (gate)
        {
            if (pending is { IsCompleted: false }) return;
            var now = clock.GetTimestamp();
            if (!force && lastStarted is long started && clock.GetElapsedTime(started, now) < Interval) return;
            lastStarted = now;
            pending = Task.Run(Collect, stop);
        }
    }

    internal async Task<JsonObject?> Get(bool wait)
    {
        Schedule();
        Task? collection;
        lock (gate) collection = pending;
        if (wait && collection is not null) await collection;
        lock (gate)
        {
            if (data is null && failure is not null) throw new InvalidOperationException(failure);
            return (JsonObject?)data?.DeepClone();
        }
    }

    internal HardwareSample Temperatures()
    {
        lock (gate)
        {
            var devices = new List<MonitorDevice>();
            var readings = new List<Reading>();
            if (data?["disks"] is not JsonArray disks) return new(readings, devices);
            foreach (var disk in disks.OfType<JsonObject>())
            {
                var id = $"disk:{Text(disk["monitor_id"]) ?? Text(disk["id"])}";
                var temperature = disk["metrics"]?["temperature_c"];
                var value = Number(temperature?["value"]);
                var status = Text(disk["smartctl_status"]) switch
                {
                    "standby" => "standby",
                    "denied" => "denied",
                    "timeout" => "timeout",
                    _ => "unavailable",
                };
                devices.Add(new(id, "disk", Text(disk["model"]) ?? id));
                readings.Add(new("disk_temperature", id, value, "°C", Text(temperature?["source"]) ?? "windows_storage",
                    sampledAtMs, value is null ? status : "read"));
            }
            return new(readings, devices);
        }
    }

    private async Task Collect()
    {
        try
        {
            if (!Available) throw new FileNotFoundException("The system monitor script is unavailable.", script);
            var shell = Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe");
            var arguments = new List<string> { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script, "-MonitorSampler" };
            if (fullHealth) arguments.Add("-StorageHealth");
            var body = await Run(shell, Path.GetDirectoryName(script)!, TimeSpan.FromSeconds(35), stop, arguments.ToArray());
            var response = JsonNode.Parse(body);
            if (response?["success"]?.GetValue<bool>() != true || response["data"] is not JsonObject result)
                throw new InvalidDataException(Text(response?["message"]) ?? "The system monitor script did not return hardware data.");
            if (result["disks"] is JsonArray disks)
            {
                await Parallel.ForEachAsync(disks.OfType<JsonObject>(), new ParallelOptions { MaxDegreeOfParallelism = 4, CancellationToken = stop },
                    async (disk, token) => await Probe(disk, token));
            }
            var now = clock.GetUtcNow();
            result["sampled_at"] = now.ToUnixTimeSeconds();
            lock (gate)
            {
                data = result;
                sampledAtMs = now.ToUnixTimeMilliseconds();
                failure = null;
            }
        }
        catch (OperationCanceledException) when (stop.IsCancellationRequested) { }
        catch (Exception exception)
        {
            Console.Error.WriteLine($"Storage detail sample: {exception.Message}");
            lock (gate) failure = exception.Message;
        }
    }

    private async Task Probe(JsonObject disk, CancellationToken token)
    {
        if (!uint.TryParse(disk["number"]?.ToJsonString(), out var number))
        {
            disk["smartctl_status"] = "unavailable";
            if (Text(disk["bus_type"]) == "NVMe") disk["nvme_status"] = "unavailable";
            return;
        }
        if (Text(disk["bus_type"]) == "NVMe") disk["nvme_status"] = Nvme(disk, number);
        var tool = Path.Combine(smartDirectory, "smartctl.exe");
        if (!File.Exists(tool) || !File.Exists(Path.Combine(smartDirectory, "drivedb.h")))
        {
            disk["smartctl_status"] = "missing";
            return;
        }
        try
        {
            var body = await Run(tool, smartDirectory, TimeSpan.FromSeconds(8), token,
                "--all", "--log=devstat", "--json=v", "--nocheck=standby,0", "-B", "drivedb.h", $"/dev/pd{number}");
            var smart = JsonNode.Parse(body);
            disk["smartctl_status"] = MergeSmart(disk, smart);
            if (fullHealth)
            {
                disk["smart_exit_status"] = smart?["smartctl"]?["exit_status"]?.DeepClone();
                if (Text(smart?["firmware_version"]) is { } firmware) disk["firmware"] = firmware;
                if (smart?["trim"]?["supported"] is JsonValue trim && trim.TryGetValue<bool>(out var supported) &&
                    disk["metrics"] is JsonObject metrics) metrics["trim_supported"] = Metric(supported, "smartctl");
            }
        }
        catch (TimeoutException) { disk["smartctl_status"] = "timeout"; }
        catch (UnauthorizedAccessException) { disk["smartctl_status"] = "denied"; }
        catch (Exception exception) when (exception is IOException or System.Text.Json.JsonException or System.ComponentModel.Win32Exception)
        {
            disk["smartctl_status"] = "failed";
        }
    }

    internal static string MergeSmart(JsonObject disk, JsonNode? smart)
    {
        var messages = smart?["smartctl"]?["messages"] as JsonArray;
        var text = string.Join(' ', messages?.Select(message => Text(message?["string"])) ?? []).ToLowerInvariant();
        if (text.Contains("is in standby") || text.Contains("is in sleep")) return "standby";
        if (!uint.TryParse(smart?["smartctl"]?["exit_status"]?.ToJsonString(), out var status) || (status & 1) != 0)
            return "failed";
        if ((status & 2) != 0)
            return text.Contains("denied") || text.Contains("administrator") ? "denied" : "unavailable";
        if (disk["metrics"] is not JsonObject target) return "failed";
        var protocol = Text(smart?["device"]?["protocol"]);
        var count = 0;
        var temperature = Number(smart?["temperature"]?["current"]);
        if (temperature is >= -80 and <= 200) Add("temperature_c", temperature);
        Add("power_on_hours", Counter(smart?["power_on_time"], "hours"));
        Add("power_cycle_count", Counter(smart, "power_cycle_count"));
        Add(protocol == "ATA" ? "estimated_spare_pct" : "spare_pct", Percent(smart?["spare_available"]?["current_percent"]));
        Add("life_remaining_pct", Remaining(smart?["endurance_used"]?["current_percent"]));
        if (smart?["smart_status"]?["passed"] is JsonValue passed && passed.TryGetValue<bool>(out var healthy)) Add("predict_failure", !healthy);
        if (protocol == "ATA")
        {
            Add("ata_errors", Counter(smart?["ata_smart_error_log"]?["summary"], "count"));
            if (smart?["ata_smart_attributes"]?["table"] is JsonArray attributes)
            {
                var hdd = Text(disk["media_type"]) == "HDD";
                foreach (var entry in attributes)
                {
                    var (metric, scale) = Text(entry?["name"]) switch
                    {
                        "Power_Cycle_Count" => ("power_cycle_count", 1u),
                        "Reallocated_Sector_Ct" when hdd => ("reallocated_sectors", 1u),
                        "Current_Pending_Sector" when hdd => ("pending_sectors", 1u),
                        "Offline_Uncorrectable" when hdd => ("offline_uncorrectable_sectors", 1u),
                        "Retired_Block_Count" => ("retired_blocks", 1u),
                        "Grown_Bad_Blocks" => ("grown_bad_blocks", 1u),
                        "Program_Fail_Count" => ("program_failures", 1u),
                        "Erase_Fail_Count" => ("erase_failures", 1u),
                        "Unexpect_Power_Loss_Ct" => ("unsafe_shutdowns", 1u),
                        "UDMA_CRC_Error_Count" => ("interface_crc_errors", 1u),
                        "Reported_Uncorrect" => ("reported_uncorrected", 1u),
                        "NAND_GiB_Written" => ("nand_bytes_written", 1u << 30),
                        "Lifetime_Writes_GiB" or "Host_Writes_GiB" => ("bytes_written", 1u << 30),
                        "Lifetime_Reads_GiB" or "Host_Reads_GiB" => ("bytes_read", 1u << 30),
                        "Host_Writes_32MiB" => ("bytes_written", 1u << 25),
                        "Host_Reads_32MiB" => ("bytes_read", 1u << 25),
                        _ => (null, 0u),
                    };
                    if (metric is not null) Add(metric, Counter(entry?["raw"], "value", scale));
                }
            }
        }
        else if (protocol == "NVMe")
        {
            var log = smart?["nvme_smart_health_information_log"];
            Add("life_remaining_pct", Remaining(log?["percentage_used"]));
            Add("spare_pct", Percent(log?["available_spare"]));
            Add("spare_threshold_pct", Percent(log?["available_spare_threshold"]));
            var warning = Number(log?["critical_warning"]);
            if (warning is >= 0 and <= 255) Add("critical_warning", warning);
            Add("bytes_read", Counter(log, "data_units_read", 512_000, skipZero: true));
            Add("bytes_written", Counter(log, "data_units_written", 512_000, skipZero: true));
            Add("power_cycle_count", Counter(log, "power_cycles"));
            Add("power_on_hours", Counter(log, "power_on_hours"));
            Add("unsafe_shutdowns", Counter(log, "unsafe_shutdowns"));
            Add("media_errors", Counter(log, "media_errors"));
            Add("error_log_entries", Counter(log, "num_err_log_entries"));
        }
        else if (protocol == "SCSI")
        {
            var log = smart?["scsi_error_counter_log"];
            Add("read_uncorrected", Counter(log?["read"], "total_uncorrected_errors"));
            Add("write_uncorrected", Counter(log?["write"], "total_uncorrected_errors"));
        }
        return count > 0 ? "read" : "unavailable";

        void Add(string name, JsonNode? value)
        {
            if (value is null) return;
            count++;
            var warning = name == "predict_failure" && value.GetValue<bool>() ||
                name == "critical_warning" && Number(value) > 0 && Number(target[name]?["value"]) == 0;
            if (target[name] is null || warning) target[name] = Metric(value, "smartctl");
        }
    }

    private static JsonObject Metric(JsonNode value, string source) => new() { ["value"] = value, ["source"] = source };
    private static string? Text(JsonNode? node) => node is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;
    private static double? Number(JsonNode? node)
    {
        if (node is JsonValue value && double.TryParse(value.ToJsonString(), NumberStyles.Float, CultureInfo.InvariantCulture, out var number) && double.IsFinite(number))
            return number;
        return null;
    }
    private static double? Percent(JsonNode? value) => Number(value) is >= 0 and <= 100 ? Number(value) : null;
    private static double? Remaining(JsonNode? value) => Number(value) is >= 0 and < 255 and var count ? Math.Max(100 - count, 0) : null;

    private static string? Counter(JsonNode? node, string key, uint scale = 1, bool skipZero = false)
    {
        var exact = Text(node?[$"{key}_s"]) ?? Text(node?[key]) ?? node?[key]?.ToJsonString();
        return UInt128.TryParse(exact, NumberStyles.None, CultureInfo.InvariantCulture, out var value) ? Scale(value, scale, skipZero) : null;
    }

    private static string? Scale(UInt128 value, uint scale, bool skipZero = false) =>
        value > UInt128.MaxValue / scale || skipZero && value == 0 ? null : (value * scale).ToString(CultureInfo.InvariantCulture);

    private static string Nvme(JsonObject disk, uint number)
    {
        using var handle = CreateFileW($@"\\.\PhysicalDrive{number}", 0, 3, IntPtr.Zero, 3, 0x80, IntPtr.Zero);
        if (handle.IsInvalid) return NvmeError();
        const int protocolSize = 40, header = 48, logSize = 512;
        var input = new uint[(header + logSize) / sizeof(uint)];
        uint[] query = [50, 0, 3, 2, 2, 0, protocolSize, logSize, 0, 0, 0, 1];
        query.CopyTo(input, 0);
        var output = new byte[header + logSize];
        if (!DeviceIoControl(handle, 0x2d1400, input, (uint)output.Length, output, (uint)output.Length, out var returned, IntPtr.Zero))
            return NvmeError();
        var offset = (long)BinaryPrimitives.ReadUInt32LittleEndian(output.AsSpan(24)) + 8;
        if (BinaryPrimitives.ReadUInt32LittleEndian(output) != header || BinaryPrimitives.ReadUInt32LittleEndian(output.AsSpan(4)) != header ||
            BinaryPrimitives.ReadUInt32LittleEndian(output.AsSpan(8)) != 3 || BinaryPrimitives.ReadUInt32LittleEndian(output.AsSpan(12)) != 2 ||
            BinaryPrimitives.ReadUInt32LittleEndian(output.AsSpan(28)) < logSize || offset < header || offset + logSize > Math.Min(returned, output.Length))
            return "failed";
        var log = output.AsSpan((int)offset, logSize);
        if (!log.ContainsAnyExcept((byte)0) || disk["metrics"] is not JsonObject target) return "unavailable";
        var kelvin = BinaryPrimitives.ReadUInt16LittleEndian(log[1..]);
        void Add(string name, JsonNode? value) { if (value is not null) target[name] = Metric(value, "NVMe SMART"); }
        if (kelvin is > 0 and < 473) Add("temperature_c", Math.Round(kelvin - 273.15, MidpointRounding.AwayFromZero));
        if (log[5] < byte.MaxValue) Add("life_remaining_pct", Math.Max(100 - log[5], 0));
        Add("bytes_read", Scale(BinaryPrimitives.ReadUInt128LittleEndian(log[32..]), 512_000, skipZero: true));
        Add("bytes_written", Scale(BinaryPrimitives.ReadUInt128LittleEndian(log[48..]), 512_000, skipZero: true));
        Add("power_on_hours", Scale(BinaryPrimitives.ReadUInt128LittleEndian(log[128..]), 1));
        Add("media_errors", Scale(BinaryPrimitives.ReadUInt128LittleEndian(log[160..]), 1));
        Add("critical_warning", (int)log[0]);
        return "read";
    }

    private static string NvmeError() => Marshal.GetLastWin32Error() switch { 5 => "denied", 1 or 50 or 87 => "unavailable", _ => "failed" };

    private static async Task<string> Run(string executable, string directory, TimeSpan limit, CancellationToken stop, params string[] args)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(stop);
        timeout.CancelAfter(limit);
        var start = new ProcessStartInfo(executable) { WorkingDirectory = directory, UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8 };
        foreach (var argument in args) start.ArgumentList.Add(argument);
        using var child = Process.Start(start) ?? throw new IOException("Could not start a hardware source.");
        child.StandardInput.Close();
        try
        {
            var output = child.StandardOutput.ReadToEndAsync(timeout.Token);
            var error = child.StandardError.ReadToEndAsync(timeout.Token);
            await Task.WhenAll(child.WaitForExitAsync(timeout.Token), output, error);
            return await output;
        }
        catch (OperationCanceledException)
        {
            try { if (!child.HasExited) child.Kill(entireProcessTree: true); }
            catch (InvalidOperationException) { }
            if (stop.IsCancellationRequested) throw;
            throw new TimeoutException($"{Path.GetFileName(executable)} timed out.");
        }
    }

    public void Dispose()
    {
        if (pending is null) return;
        try { pending.Wait(TimeSpan.FromSeconds(2)); }
        catch (AggregateException exception) when (exception.InnerExceptions.All(error => error is OperationCanceledException)) { }
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    private static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint creation, uint attributes, IntPtr template);

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DeviceIoControl(SafeFileHandle handle, uint code, uint[] input, uint inputSize,
        [Out] byte[] output, uint outputSize, out uint returned, IntPtr overlapped);
}
