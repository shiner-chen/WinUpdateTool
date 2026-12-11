using System.Text.Json;

namespace Adlink.Sensors.Monitoring;

internal sealed class MonitorSession : IDisposable
{
    private const long LiveWindowMs = 120_000;
    private static readonly TimeSpan ResourceInterval = TimeSpan.FromSeconds(1);
    private static readonly TimeSpan HardwareInterval = TimeSpan.FromSeconds(2);
    private static readonly TimeSpan LeaseTimeout = TimeSpan.FromSeconds(10);
    private static readonly string[] DefaultOverlayMetrics =
    ["cpu_usage", "cpu_temperature", "gpu_usage", "gpu_temperature", "memory_usage", "memory_used", "gpu_memory_usage", "gpu_memory_used"];
    private static readonly HashSet<string> OverlayMetrics = new(DefaultOverlayMetrics.Concat(
    ["cpu_power", "cpu_frequency", "gpu_power", "gpu_hotspot", "gpu_memory_temperature", "gpu_frequency", "gpu_fan",
     "vrm_temperature", "disk_temperature", "cpu_fan", "disk_usage", "network_receive", "network_send", "fps", "low_1pct", "low_0_1pct", "animation_error_ms", "gpu_busy_ms", "display_latency_ms", "generated_frames"]), StringComparer.Ordinal);

    private readonly object gate = new();
    private readonly TimeProvider clock;
    private readonly CancellationTokenSource stopping = new();
    private readonly Dictionary<string, long> leases = new(StringComparer.Ordinal);
    private readonly Queue<(long Stamp, IReadOnlyList<Reading> Readings)> history = new();
    private readonly WindowsResources resources;
    private readonly HardwareSensors hardware;
    private readonly StorageDetails storage;
    private readonly CaptureSession capture;
    private readonly PresentMonTracker fps;
    private readonly string preferenceFile;
    private readonly Task loop;
    private Task<HardwareSample>? samplingHardware;
    private long? previousResources, previousHardware, previousFps, legacyResourcesAt;
    private TaskCompletionSource<PerformanceSample>? pendingResources;
    private bool refresh;
    private long sequence;
    private ResourceSample? resourceSample;
    private HardwareSample? hardwareSample;
    private IReadOnlyList<Reading> readings = [];
    private IReadOnlyList<MonitorDevice> devices = [];

    internal MonitorSession(TimeProvider? timeProvider = null)
    {
        clock = timeProvider ?? TimeProvider.System;
        var root = Environment.GetEnvironmentVariable("ADLINK_MONITOR_ROOT") ?? Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "..", ".."));
        var reportDirectory = Environment.GetEnvironmentVariable("ADLINK_MONITOR_REPORT_DIR") ?? CaptureSession.DefaultReportDirectory();
        var userDirectory = Environment.GetEnvironmentVariable("ADLINK_MONITOR_STATE_DIR") ??
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ADLINK Maintenance Tool");
        preferenceFile = Path.Combine(userDirectory, "monitor-overlay.json");
        resources = new(clock);
        hardware = new(clock);
        storage = new(root, clock, stopping.Token);
        capture = new(reportDirectory, clock);
        fps = new(Path.Combine(root, "tools", "presentmon", "PresentMon.exe"), clock);
        loop = Task.Run(Run);
    }

    internal object Sources => new { windows_resources = OperatingSystem.IsWindows(), hardware = HardwareSensors.IsSupported, storage = storage.Available, fps = fps.State().Available };

    internal async Task<object?> Execute(string action, JsonElement args)
    {
        if (action == "resources") return await CompatibilityResources();
        if (action == "storage") return await storage.Get(Protocol.OptionalBool(args, "wait") ?? false);
        lock (gate)
        {
            return action switch
            {
                "snapshot" => Snapshot(Protocol.OptionalString(args, "window") ?? "live", Protocol.OptionalBool(args, "history") ?? true),
                "consumer.renew" => Lease(Consumer(args), true),
                "consumer.release" => Lease(Consumer(args), false),
                "refresh" => Refresh(),
                "capture.start" => capture.Start(Protocol.OptionalInt(args, "duration_minutes") ?? 5, Protocol.OptionalString(args, "model")),
                "capture.stop" => StopCapture(),
                "capture.export" => capture.Export(Protocol.RequiredString(args, "id"), Protocol.OptionalString(args, "format")),
                "capture.report" or "report.resolve" => new { path = capture.ResolveReport(Protocol.RequiredString(args, "id"), Protocol.RequiredString(args, "format")) },
                "fps.targets" => fps.Targets(),
                "fps.configure" => ConfigureFps(args),
                "overlay.preferences.get" => ReadPreferences(),
                "overlay.preferences.set" => WritePreferences(args),
                "shutdown" => new { accepted = true },
                _ => throw new NotSupportedException($"Unknown monitor action: {action}."),
            };
        }
    }

    private async Task<PerformanceSample?> CompatibilityResources()
    {
        Task<PerformanceSample> waiting;
        lock (gate)
        {
            var now = clock.GetTimestamp();
            legacyResourcesAt = now;
            if (resourceSample is not null && previousResources is long previous && clock.GetElapsedTime(previous, now) < LeaseTimeout)
                return resourceSample.Legacy;
            pendingResources ??= new(TaskCreationOptions.RunContinuationsAsynchronously);
            waiting = pendingResources.Task;
        }
        try { return await waiting.WaitAsync(TimeSpan.FromSeconds(3), stopping.Token); }
        catch (TimeoutException) { return null; }
    }

    private static string Consumer(JsonElement args)
    {
        var consumer = Protocol.OptionalString(args, "consumer_id") ?? Protocol.RequiredString(args, "lease_id");
        return consumer.Length <= 128 ? consumer : throw new ArgumentException("Consumer ID exceeds 128 characters.");
    }

    private object Lease(string consumer, bool renew)
    {
        if (renew) leases[consumer] = clock.GetTimestamp();
        else leases.Remove(consumer);
        return new { accepted = true };
    }

    private object Refresh()
    {
        refresh = true;
        storage.Schedule(force: true);
        return new { accepted = true };
    }

    private object StopCapture()
    {
        capture.AppendFrames(fps.DrainFrames());
        return capture.Stop();
    }

    private object ConfigureFps(JsonElement args)
    {
        var enabled = Protocol.OptionalBool(args, "enabled") ?? throw new ArgumentException("enabled is required.");
        var mode = Protocol.OptionalString(args, "mode") ?? "foreground";
        var target = Protocol.OptionalInt(args, "target_pid");
        capture.AppendFrames(fps.DrainFrames());
        return fps.Configure(enabled, mode, target);
    }

    private async Task Run()
    {
        using var timer = new PeriodicTimer(TimeSpan.FromMilliseconds(200), clock);
        try
        {
            do { Collect(); } while (await timer.WaitForNextTickAsync(stopping.Token));
        }
        catch (OperationCanceledException) when (stopping.IsCancellationRequested) { }
        catch (Exception exception) { Console.Error.WriteLine($"Monitor background sampling: {exception}"); }
    }

    private void Collect()
    {
        var now = clock.GetTimestamp();
        bool collectResources;
        lock (gate)
        {
            foreach (var lease in leases.Where(entry => clock.GetElapsedTime(entry.Value, now) >= LeaseTimeout).ToArray()) leases.Remove(lease.Key);
            if (fps.IsEnabled && Due(previousFps, now, TimeSpan.FromMilliseconds(400)))
            {
                fps.Tick();
                capture.AppendFrames(fps.DrainFrames());
                previousFps = now;
            }
            capture.Tick();
            if (samplingHardware?.IsCompleted == true)
            {
                hardwareSample = samplingHardware.GetAwaiter().GetResult();
                samplingHardware = null;
            }
            var active = leases.Count > 0 || capture.IsRunning;
            if ((active || refresh) && samplingHardware is null && (refresh || Due(previousHardware, now, HardwareInterval)))
            {
                samplingHardware = Task.Run(hardware.Sample);
                previousHardware = now;
            }
            if (active) storage.Schedule();
            var legacyActive = legacyResourcesAt is long legacy && clock.GetElapsedTime(legacy, now) < TimeSpan.FromSeconds(5);
            collectResources = (active || refresh || legacyActive) && Due(previousResources, now, ResourceInterval);
            if (collectResources)
            {
                previousResources = now;
                refresh = false;
            }
        }
        if (!collectResources) return;
        ResourceSample sample;
        try { sample = resources.Sample(); }
        catch (Exception exception)
        {
            Console.Error.WriteLine($"Windows resource sample: {exception.Message}");
            return;
        }
        var stamp = sample.Legacy.SampledAtMs;
        lock (gate)
        {
            resourceSample = sample;
            pendingResources?.TrySetResult(sample.Legacy);
            pendingResources = null;
            var currentHardware = hardwareSample ?? HardwareSensors.Missing(stamp, "warming_up");
            var currentStorage = storage.Temperatures();
            // Retain source timestamps in current readings. History timestamps represent observation ticks.
            readings = GpuUtilization.Merge(sample.Readings.Concat(currentHardware.Readings.Select(reading => MarkStale(reading, stamp, 6_000))), currentHardware.Devices)
                .Concat(currentStorage.Readings.Select(reading => MarkStale(reading, stamp, 75_000))).ToArray();
            devices = currentHardware.Devices.Concat(sample.Devices).Concat(currentStorage.Devices).DistinctBy(device => device.Id).ToArray();
            var observations = (fps.IsEnabled ? readings.Concat(fps.Readings()) : readings).ToArray();
            history.Enqueue((stamp, observations.Select(reading => reading with { SampledAtMs = stamp }).ToArray()));
            TrimHistory(stamp);
            sequence++;
            capture.Append(stamp, observations, devices);
        }
    }

    private bool Due(long? previous, long now, TimeSpan interval) => previous is not long stamp || clock.GetElapsedTime(stamp, now) >= interval;

    private void TrimHistory(long now)
    {
        while (history.TryPeek(out var sample) && (sample.Stamp < now - LiveWindowMs || history.Count > 125)) history.Dequeue();
    }

    private static Reading MarkStale(Reading reading, long now, long threshold) => reading.SampledAtMs is long stamp && now - stamp > threshold
        ? reading with { Value = null, Status = "stale" } : reading;

    private object Snapshot(string view, bool includeHistory)
    {
        if (view is not ("live" or "capture")) throw new ArgumentException("window must be live or capture.");
        var now = clock.GetUtcNow().ToUnixTimeMilliseconds();
        TrimHistory(now);
        var window = new TimeWindow(now - LiveWindowMs, now);
        IReadOnlyList<MetricSeries> series = [];
        if (view == "capture" && includeHistory) (window, series) = capture.WindowHistory();
        else if (includeHistory)
            series = history.SelectMany(sample => sample.Readings).GroupBy(reading => (reading.MetricId, reading.DeviceId))
                .Select(group => new MetricSeries(group.Key.MetricId, group.Key.DeviceId, group.ToArray())).ToArray();
        var current = readings.Select(reading => MarkStale(reading, now, reading.MetricId == "disk_temperature" ? 75_000 : 6_000))
            .Concat(fps.Readings()).ToArray();
        return new { sequence, sampled_at_ms = resourceSample?.Legacy.SampledAtMs, window, readings = current, series, devices,
            network_adapters = resourceSample?.Adapters ?? [], cpu_threads = Environment.ProcessorCount,
            capture = capture.State(), fps = fps.State(), resources = resourceSample?.Legacy };
    }

    private OverlayPreferences ReadPreferences()
    {
        try
        {
            if (File.Exists(preferenceFile))
            {
                using var stored = JsonDocument.Parse(File.ReadAllText(preferenceFile));
                return ParsePreferences(stored.RootElement, Defaults());
            }
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or ArgumentException or JsonException)
        {
            Console.Error.WriteLine($"Overlay preferences: {exception.Message}");
        }
        return Defaults();
    }

    private OverlayPreferences WritePreferences(JsonElement args)
    {
        var preferences = ParsePreferences(args, ReadPreferences());
        Directory.CreateDirectory(Path.GetDirectoryName(preferenceFile)!);
        var temp = preferenceFile + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            File.WriteAllText(temp, JsonSerializer.Serialize(preferences, Protocol.Json));
            File.Move(temp, preferenceFile, overwrite: true);
        }
        finally { File.Delete(temp); }
        return preferences;
    }

    private static OverlayPreferences ParsePreferences(JsonElement args, OverlayPreferences current)
    {
        if (args.ValueKind != JsonValueKind.Object) throw new ArgumentException("Overlay preferences must be an object.");
        var size = Protocol.OptionalString(args, "size") ?? current.Size;
        var corner = Protocol.OptionalString(args, "corner") ?? current.Corner;
        if (size is not ("small" or "medium" or "large")) throw new ArgumentException("Unknown overlay size.");
        if (corner is not ("top_left" or "top_right" or "bottom_left" or "bottom_right")) throw new ArgumentException("Unknown overlay corner.");
        var metrics = current.Metrics;
        if (args.TryGetProperty("metrics", out var requested))
        {
            if (requested.ValueKind != JsonValueKind.Array || requested.GetArrayLength() > OverlayMetrics.Count)
                throw new ArgumentException("metrics must be an array of supported metrics.");
            var selected = new List<string>();
            foreach (var item in requested.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.String || item.GetString() is not { } id || !OverlayMetrics.Contains(id))
                    throw new ArgumentException("Unknown overlay metric.");
                if (!selected.Contains(id)) selected.Add(id);
            }
            metrics = selected;
        }
        return new(size, corner, metrics, Protocol.OptionalBool(args, "always_on_top") ?? current.AlwaysOnTop);
    }

    private static OverlayPreferences Defaults() => new("medium", "top_right", DefaultOverlayMetrics, true);

    public void Dispose()
    {
        stopping.Cancel();
        loop.GetAwaiter().GetResult();
        capture.AppendFrames(fps.DrainFrames());
        fps.Dispose();
        capture.Dispose();
        storage.Dispose();
        resources.Dispose();
        if (samplingHardware is null || samplingHardware.Wait(TimeSpan.FromSeconds(2))) hardware.Dispose();
        stopping.Dispose();
    }

    private sealed record OverlayPreferences(string Size, string Corner, IReadOnlyList<string> Metrics, bool AlwaysOnTop);
}
