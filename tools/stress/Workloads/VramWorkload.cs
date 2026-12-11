using System.Diagnostics;
using System.Globalization;
using System.Text.RegularExpressions;

namespace Adlink.Stress;

internal sealed class VramWorkload(string toolsRoot, GpuWorkload gpu) : IWorkload
{
    private (string? Path, WorkloadCapability Capability) Locate() => StressPlugin.Locate(toolsRoot,
        "memtest-vulkan", "memtest-vulkan/win-x64/memtest_vulkan_v0.5.0.exe", "vram_helper");

    public async ValueTask<WorkloadCapability> ProbeAsync(PhaseRequest phase, CancellationToken token)
    {
        var plugin = Locate();
        if (plugin.Path is null) return plugin.Capability;
        var options = (phase.Configuration.Gpu ?? new()) with { Renderer = "vulkan", ErrorCheck = true };
        var device = await gpu.ProbeAsync(phase with { Configuration = phase.Configuration with { Gpu = options } }, token);
        return device.Available ? device with { Version = plugin.Capability.Version } : device;
    }

    public async Task RunAsync(PhaseExecution execution, Func<WorkloadEvent, ValueTask> emit, CancellationToken token)
    {
        var plugin = Locate();
        var device = await ProbeAsync(execution.Request, token);
        if (plugin.Path is null || device.DeviceName is null) throw new InvalidOperationException(device.Reason);
        token.ThrowIfCancellationRequested();
        var start = new ProcessStartInfo(plugin.Path) { UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardOutput = true, RedirectStandardError = true, WorkingDirectory = Path.GetDirectoryName(plugin.Path)! };
        start.ArgumentList.Add("1"); // The single supported device has display label 1 in v0.5.0.
        using var child = Process.Start(start) ?? throw new IOException("vram_start_failed");
        var parser = new VramEvidence(device.DeviceName, 1);
        WorkloadEvent? latest = null;
        using var forced = new CancellationTokenSource();
        using var registration = token.Register(() => forced.CancelAfter(TimeSpan.FromMilliseconds(250)));
        var diagnostics = child.StandardError.BaseStream.CopyToAsync(Stream.Null, forced.Token);
        bool cancelled = false;
        try
        {
            while (await child.StandardOutput.ReadLineAsync(forced.Token) is { } line)
            {
                var result = parser.Read(line);
                if (result is null) continue;
                await emit(result with { DeviceId = device.DeviceId });
                if (result.Type == "error") return;
                if (result.Type == "stats") latest = result;
            }
            await child.WaitForExitAsync(forced.Token);
            await diagnostics;
            if (child.ExitCode != 0) { await emit(new("error", Message: "vram_process_failed")); return; }
        }
        catch (OperationCanceledException) when (forced.IsCancellationRequested) { cancelled = true; }
        finally
        {
            if (!child.HasExited) child.Kill(entireProcessTree: true);
            await child.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(4));
            try { await diagnostics; }
            catch (OperationCanceledException) when (forced.IsCancellationRequested) { }
        }
        if (latest is not null)
        {
            bool extended = execution.Duration > TimeSpan.FromMinutes(5) && !cancelled;
            await emit(latest with { Type = "done", Outcome = extended ? "partial" : null,
                Message = extended ? "vram_engine_duration_limit" : null });
        }
    }
}

internal sealed class VramEvidence(string deviceName, int label)
{
    private static readonly Regex selection = new(@"\btest of\s+(\d+):\s+Bus=\S+\s+DevId=\S+\s+\d+GB\s+(.+)$", RegexOptions.CultureInvariant | RegexOptions.IgnoreCase);
    private static readonly Regex stats = new(@"^\s*(\d+)\s+iteration\.\s+Passed\s+\d+(?:\.\d+)?\s+seconds\s+written:\s*([\d.]+)GB\s+([\d.]+)GB/s(?:ec)?\s+checked:\s*([\d.]+)GB\s+([\d.]+)GB/s(?:ec)?\s*$", RegexOptions.CultureInvariant);
    private bool ready;
    private long iteration, written, verified;

    internal WorkloadEvent? Read(string line)
    {
        var selected = selection.Match(line);
        if (selected.Success)
        {
            ready = selected.Groups[1].Value == label.ToString(CultureInfo.InvariantCulture) &&
                string.Equals(selected.Groups[2].Value.Trim(), deviceName, StringComparison.OrdinalIgnoreCase);
            return ready ? new("device_ready", Message: line) : new("error", Message: "vram_wrong_device");
        }
        if (line.Contains("Error found.", StringComparison.Ordinal)) return new("error", iteration, Message: line);
        if (!ready) return null;
        var values = stats.Match(line);
        if (!values.Success || !long.TryParse(values.Groups[1].Value, out long next) || next <= iteration) return null;
        iteration = next;
        written = checked(written + Bytes(values.Groups[2].Value));
        verified = checked(verified + Bytes(values.Groups[4].Value));
        return new("stats", iteration, BytesWritten: written, BytesVerified: verified,
            WriteBytesPerSecond: Bytes(values.Groups[3].Value), ReadBytesPerSecond: Bytes(values.Groups[5].Value));
    }

    private static long Bytes(string gb) => checked((long)(decimal.Parse(gb, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture) * 1_000_000_000));
}
