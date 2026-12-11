using System.Diagnostics;
using System.Globalization;
using System.Text.Json;

namespace Adlink.Stress;

internal sealed class HardwareEventCollector(string script)
{
    internal async Task<HardwareEventResult> CollectAsync(StressRun run)
    {
        if (!OperatingSystem.IsWindows() || run.FinishedAt is not { } end || !File.Exists(script)) return new("unavailable", [], []);
        var shell = Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe");
        var start = new ProcessStartInfo(shell) { CreateNoWindow = true, UseShellExecute = false,
            RedirectStandardOutput = true, RedirectStandardError = true, StandardOutputEncoding = System.Text.Encoding.UTF8 };
        foreach (string arg in new[] { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script,
            "-StartUnixMs", run.StartedAt.ToUnixTimeMilliseconds().ToString(CultureInfo.InvariantCulture),
            "-EndUnixMs", end.ToUnixTimeMilliseconds().ToString(CultureInfo.InvariantCulture) }) start.ArgumentList.Add(arg);
        try
        {
            using var child = Process.Start(start) ?? throw new IOException("Event collector did not start.");
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(4));
            try
            {
                var text = child.StandardOutput.ReadToEndAsync(timeout.Token);
                var errors = child.StandardError.BaseStream.CopyToAsync(Stream.Null, timeout.Token);
                await Task.WhenAll(child.WaitForExitAsync(timeout.Token), text, errors);
                if (child.ExitCode != 0) return new("failed", [], []);
                var result = JsonSerializer.Deserialize<HardwareEventResult>(await text, Protocol.Json);
                if (result is null) return new("failed", [], []);
                var events = result.Events.Where(item => item.At >= run.StartedAt && item.At < end).OrderBy(item => item.At);
                return result with { Events = Assign(run.Phases, events) };
            }
            finally { if (!child.HasExited) child.Kill(entireProcessTree: true); }
        }
        catch (OperationCanceledException) { return new("timeout", [], []); }
        catch (Exception error) when (error is IOException or JsonException or System.ComponentModel.Win32Exception or InvalidOperationException)
        {
            Console.Error.WriteLine(error.Message);
            return new("failed", [], []);
        }
    }

    internal static HardwareEvent[] Assign(IReadOnlyList<PhaseResult> phases, IEnumerable<HardwareEvent> events) =>
        events.Select(item => item with { PhaseId = phases.FirstOrDefault(phase =>
            phase.StartedAt <= item.At && item.At < phase.FinishedAt)?.PhaseId }).ToArray();
}

internal sealed record HardwareEvent(DateTimeOffset At, string Provider, int Id, long RecordId, string Severity, Guid? PhaseId = null);
internal sealed record HardwareEventResult(string Status, HardwareEvent[] Events, JsonElement[] Details);
