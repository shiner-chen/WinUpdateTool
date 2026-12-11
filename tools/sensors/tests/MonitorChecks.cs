using System.Diagnostics;
using System.Text.Json;

if (args.FirstOrDefault() is "capture" or "fps") { await CaptureChecks.Run(args[0]); return; }
if (args.FirstOrDefault() is "hardware") { SourceChecks.Run(); return; }
if (args.FirstOrDefault() is "leases") { await LeaseChecks.Run(); return; }

var executable = args.Length > 1 ? args[1] : Path.GetFullPath(Path.Combine(
    AppContext.BaseDirectory, "..", "..", "..", "..", "bin",
    new DirectoryInfo(AppContext.BaseDirectory).Parent!.Name, "net10.0-windows", "adlink-sensors.exe"));
var start = new ProcessStartInfo(executable, "monitor")
{
    UseShellExecute = false,
    RedirectStandardInput = true,
    RedirectStandardOutput = true,
    CreateNoWindow = true,
};
var fixtureState = Path.Combine(AppContext.BaseDirectory, $"monitor-checks-{Guid.NewGuid():N}");
start.Environment["ADLINK_MONITOR_STATE_DIR"] = fixtureState;
using var process = Process.Start(start) ?? throw new InvalidOperationException("The sampler did not start.");
try
{
    var ready = await Read();
    Check(ready.GetProperty("version").GetInt32() == 1 && ready.GetProperty("ready").GetBoolean(), "The sampler declares protocol 1 readiness.");
    var wrongVersion = await Request("snapshot", version: 2);
    Check(!wrongVersion.GetProperty("ok").GetBoolean(), "Unknown versions receive a correlated error.");
    var wrongAction = await Request("not-a-command");
    Check(!wrongAction.GetProperty("ok").GetBoolean(), "Unknown actions receive a correlated error.");
    var preferences = (await Request("overlay.preferences.get")).GetProperty("data");
    Check(preferences.GetProperty("size").GetString() == "medium", "An overlay starts with the default size.");
    var change = await Request("overlay.preferences.set", new { size = "small", corner = "bottom_right", metrics = new[] { "cpu_usage" }, always_on_top = false });
    Check(change.GetProperty("ok").GetBoolean(), "Valid overlay preferences save.");
    Check((await Request("overlay.preferences.set", new { size = "enormous" })).GetProperty("ok").GetBoolean() == false, "Invalid overlay settings fail.");
    var stored = (await Request("overlay.preferences.get")).GetProperty("data");
    Check(stored.GetProperty("size").GetString() == "small" && stored.GetProperty("corner").GetString() == "bottom_right" &&
        !stored.GetProperty("always_on_top").GetBoolean() && stored.GetProperty("metrics")[0].GetString() == "cpu_usage", "Valid stored preferences survive an invalid update.");
    var empty = (await Request("snapshot")).GetProperty("data");
    Check(empty.GetProperty("sequence").GetInt64() == 0, "An unleased snapshot stays read-only.");
    await Task.Delay(1250);
    var stillEmpty = (await Request("snapshot")).GetProperty("data");
    Check(stillEmpty.GetProperty("sequence").GetInt64() == 0, "Idle sessions do not poll in the background.");

    Check((await Request("consumer.renew", new { consumer_id = "page" })).GetProperty("ok").GetBoolean(), "The page acquires a lease.");
    var first = await NextSample(0);
    var resource = first.GetProperty("resources");
    Check(resource.GetProperty("warming_up").GetBoolean(), "The first CPU/PDH sample is warming up.");
    Check(resource.GetProperty("cpu_pct").ValueKind == JsonValueKind.Null, "CPU warmup is an explicit null.");
    Check(resource.GetProperty("memory").GetProperty("total_bytes").GetUInt64() > 0, "Win32 physical memory is available during warmup.");
    var sequence = first.GetProperty("sequence").GetInt64();
    await Request("consumer.renew", new { consumer_id = "overlay" });
    await Request("consumer.release", new { consumer_id = "page" });
    var next = await NextSample(sequence);
    resource = next.GetProperty("resources");
    Check(!resource.GetProperty("warming_up").GetBoolean(), "The remaining lease produces a second, warmed sample.");
    Check(resource.GetProperty("cpu_pct").GetDouble() is >= 0 and <= 100, "English PDH CPU usage is valid after warmup.");
    Check(next.GetProperty("network_adapters").ValueKind == JsonValueKind.Array, "The resource snapshot includes the adapter summary.");
    Check(resource.GetProperty("system_volume").GetProperty("total_bytes").GetUInt64() > 0, "Win32 reports the system volume capacity.");
    Check(next.GetProperty("series").EnumerateArray().Any(series => series.GetProperty("metric_id").GetString() == "cpu_usage" && series.GetProperty("samples").GetArrayLength() >= 2), "The live series includes both readings.");
    await Request("consumer.release", new { consumer_id = "overlay" });
    await Task.Delay(1400);
    var paused = (await Request("snapshot")).GetProperty("data");
    Check(paused.GetProperty("sequence").GetInt64() == next.GetProperty("sequence").GetInt64(), "Releasing all leases stops resource sampling.");
    Check((await Request("refresh")).GetProperty("ok").GetBoolean(), "A manual refresh is accepted without an active lease.");
    await NextSample(paused.GetProperty("sequence").GetInt64());
    Check((await Request("shutdown")).GetProperty("ok").GetBoolean(), "Shutdown receives a reply before exit.");
    using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
    await process.WaitForExitAsync(timeout.Token);
    Check(process.ExitCode == 0, "The helper exits cleanly on shutdown.");
    Console.WriteLine("NDJSON handshake, lifecycle, independent leases and Windows resource samples passed.");
}
finally
{
    if (!process.HasExited) process.Kill(entireProcessTree: true);
    if (Directory.Exists(fixtureState))
    {
        File.Delete(Path.Combine(fixtureState, "monitor-overlay.json"));
        Directory.Delete(fixtureState);
    }
}

async Task<JsonElement> Request(string action, object? payload = null, int version = 1)
{
    var id = Guid.NewGuid().ToString("N");
    await process.StandardInput.WriteLineAsync(JsonSerializer.Serialize(new { version, id, action, args = payload ?? new { } }));
    await process.StandardInput.FlushAsync();
    var reply = await Read();
    Check(reply.GetProperty("id").GetString() == id, "The reply retains the request ID.");
    return reply;
}

async Task<JsonElement> Read()
{
    using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
    var line = await process.StandardOutput.ReadLineAsync(timeout.Token);
    Check(line is not null, "The sampler responds over NDJSON.");
    using var document = JsonDocument.Parse(line!);
    return document.RootElement.Clone();
}

static void Check(bool condition, string message)
{
    if (!condition) throw new InvalidOperationException(message);
}

async Task<JsonElement> NextSample(long sequence)
{
    var timer = Stopwatch.StartNew();
    do
    {
        var snapshot = (await Request("snapshot")).GetProperty("data");
        if (snapshot.GetProperty("sequence").GetInt64() > sequence) return snapshot;
        await Task.Delay(100);
    } while (timer.Elapsed < TimeSpan.FromSeconds(5));
    throw new TimeoutException("A newer resource sample did not arrive.");
}
