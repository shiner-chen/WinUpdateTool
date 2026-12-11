using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json.Serialization;

namespace Adlink.Sensors.Monitoring;

public sealed record FpsTarget(int Pid, string Name);
public sealed record FpsStatus(
    bool Enabled, bool Available, string Mode, int? TargetPid, string? TargetName,
    string Status, string? Error = null, long? SampledAtMs = null, double? Fps = null,
    [property: JsonPropertyName("low_1pct")] double? Low1Pct = null,
    [property: JsonPropertyName("low_0_1pct")] double? Low01Pct = null,
    double? AnimationErrorMs = null, double? GpuBusyMs = null, double? DisplayLatencyMs = null,
    int? GeneratedFrames = null, string? SwapChain = null);

public sealed record FrameSample(
    long SampledAtMs, long SourceQpc, int TargetPid, string TargetName, long TargetStartedAtMs,
    string SwapChain, double? FrameTimeMs, double? CpuFrameTimeMs, string? FrameType,
    double? AnimationErrorMs, double? GpuBusyMs, double? DisplayLatencyMs)
{
    [JsonIgnore]
    public bool IsGenerated => FrameType is "Intel XeSS-FG" or "AMD AFMF";
}

public sealed class PresentMonTracker : IDisposable
{
    private const int LiveWindowMs = 10_000;
    private const int MaximumFrames = 32_768;
    private const string Source = "PresentMon";
    private static readonly HashSet<string> ForegroundExceptions = new(StringComparer.OrdinalIgnoreCase)
    {
        "adlink-maintenance-tool", "adlink-sensors", "adlinkctl", "PresentMon", "msedgewebview2",
        "explorer", "dwm", "sihost", "ShellExperienceHost", "StartMenuExperienceHost", "SearchHost", "LockApp",
    };
    private readonly object gate = new();
    private readonly string executable;
    private readonly TimeProvider clock;
    private readonly int windowsSession;
    private Acquisition? acquisition;
    private Identity? attemptedTarget;
    private Task? cleanup;
    private readonly Queue<FrameSample> recent = new();
    private readonly List<FrameSample> pending = [];
    private string mode = "foreground";
    private int? manualPid;
    private bool enabled;
    private bool disposed;
    private FpsStatus state;

    public PresentMonTracker(string executablePath, TimeProvider? clock = null)
    {
        executable = Path.GetFullPath(executablePath);
        this.clock = clock ?? TimeProvider.System;
        using var current = Process.GetCurrentProcess();
        windowsSession = OperatingSystem.IsWindows() ? current.SessionId : 0;
        state = new(false, Available(), mode, null, null, "disabled");
    }

    public bool IsEnabled { get { lock (gate) return enabled; } }
    public FpsStatus State() { lock (gate) return state; }

    public FpsStatus Configure(bool enabled, string mode, int? pid)
    {
        if (mode is not ("foreground" or "manual")) throw new ArgumentException("Unknown FPS targeting mode.", nameof(mode));
        if (enabled && mode == "manual" && pid is not > 0) throw new ArgumentException("Manual mode requires a process ID.", nameof(pid));
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(disposed, this);
            if (this.enabled != enabled || this.mode != mode || manualPid != pid)
            {
                FinishTarget();
                attemptedTarget = null;
                this.enabled = enabled;
                this.mode = mode;
                manualPid = pid;
            }
            Tick();
            return state;
        }
    }

    public IReadOnlyList<FpsTarget> Targets()
    {
        if (!OperatingSystem.IsWindows()) return [];
        var targets = new List<FpsTarget>();
        foreach (var process in Process.GetProcesses())
        {
            using (process)
            {
                if (IdentityOf(process) is { } identity)
                    targets.Add(new FpsTarget(identity.Pid, identity.Name));
            }
        }
        return targets.OrderBy(target => target.Name, StringComparer.CurrentCultureIgnoreCase).ThenBy(target => target.Pid).ToArray();
    }

    public void Tick()
    {
        lock (gate)
        {
            if (!enabled || !Available())
            {
                state = new(enabled, Available(), mode, null, null, enabled ? "unavailable" : "disabled");
                return;
            }
            var target = CurrentTarget();
            if (target != attemptedTarget)
            {
                FinishTarget();
                attemptedTarget = null;
            }
            if (target is null)
            {
                state = new(true, true, mode, manualPid, null, "waiting");
                return;
            }

            if (acquisition is null)
            {
                if (attemptedTarget == target) return;
                state = new(true, true, mode, target.Pid, target.Name, "waiting");
                if (cleanup is { IsCompleted: false }) return;
                attemptedTarget = target;
                try { acquisition = Acquisition.Start(executable, target, clock); }
                catch (Win32Exception issue) { state = state with { Status = issue.NativeErrorCode is 5 or 740 ? "denied" : "failed", Error = issue.Message }; }
                catch (Exception issue) when (issue is IOException or InvalidOperationException) { state = state with { Status = "failed", Error = issue.Message }; }
                if (acquisition is null) return;
            }

            CollectFrames(acquisition);
            if (acquisition.Process.HasExited)
            {
                // Reap stream events before checking the diagnostic from an exited process.
                acquisition.Process.WaitForExit();
                var detail = acquisition.Error;
                var denied = acquisition.Process.ExitCode is 5 or 740 ||
                    detail.Contains("access denied", StringComparison.OrdinalIgnoreCase) ||
                    detail.Contains("access is denied", StringComparison.OrdinalIgnoreCase);
                var status = denied ? "denied" : "failed";
                state = new(true, true, mode, target.Pid, target.Name, status, string.IsNullOrEmpty(detail) ? "PresentMon exited." : detail);
                FinishTarget();
                return;
            }

            var cutoff = clock.GetUtcNow().ToUnixTimeMilliseconds() - LiveWindowMs;
            while (recent.TryPeek(out var point) && (point.SampledAtMs < cutoff || recent.Count > MaximumFrames)) recent.Dequeue();
            var frames = recent.Where(frame => frame.FrameTimeMs is > 0 && frame.SampledAtMs >= cutoff)
                .GroupBy(frame => frame.SwapChain, StringComparer.Ordinal)
                .OrderByDescending(group => group.Count()).ThenBy(group => group.Key, StringComparer.Ordinal)
                .FirstOrDefault()?.ToArray();
            if (frames is not { Length: > 1 })
            {
                state = new(true, true, mode, target.Pid, target.Name, "waiting");
                return;
            }
            var summary = Summarize(frames);
            state = new(true, true, mode, target.Pid, target.Name, "read", SampledAtMs: frames.Max(frame => frame.SampledAtMs),
                Fps: summary.Fps, Low1Pct: summary.Low1Pct, Low01Pct: summary.Low01Pct,
                AnimationErrorMs: Mean(frames, frame => frame.AnimationErrorMs), GpuBusyMs: Mean(frames, frame => frame.GpuBusyMs),
                DisplayLatencyMs: Mean(frames, frame => frame.DisplayLatencyMs),
                GeneratedFrames: frames.Any(frame => frame.FrameType is not null) ? frames.Count(frame => frame.IsGenerated) : null,
                SwapChain: frames[0].SwapChain);
        }
    }

    public IReadOnlyList<FrameSample> DrainFrames()
    {
        lock (gate)
        {
            if (acquisition is not null) CollectFrames(acquisition);
            if (pending.Count == 0) return [];
            var frames = pending.ToArray();
            pending.Clear();
            return frames;
        }
    }

    public IReadOnlyList<Reading> Readings()
    {
        lock (gate)
        {
            var id = state.TargetPid.HasValue && attemptedTarget is { } identity
                ? $"fps-{identity.Pid}-{identity.StartedAtMs}-{state.SwapChain}" : "fps";
            var quality = state.Status switch { "read" => "read", "waiting" => "warming_up", "denied" => "denied", "failed" => "failed", _ => "unavailable" };
            var values = new (string Name, double? Value, string Unit)[]
            {
                ("fps", state.Fps, "fps"), ("low_1pct", state.Low1Pct, "fps"), ("low_0_1pct", state.Low01Pct, "fps"),
                ("animation_error_ms", state.AnimationErrorMs, "ms"), ("gpu_busy_ms", state.GpuBusyMs, "ms"),
                ("display_latency_ms", state.DisplayLatencyMs, "ms"), ("generated_frames", state.GeneratedFrames, "count"),
            };
            return values.Select(value => new Reading(value.Name, id, value.Value, value.Unit, Source,
                state.SampledAtMs, quality == "read" && value.Value is null ? "unavailable" : quality)).ToArray();
        }
    }

    private static double? Mean(IEnumerable<FrameSample> frames, Func<FrameSample, double?> select) => frames.Select(select).Average();

    public static (double? Fps, double? Low1Pct, double? Low01Pct) Summarize(IReadOnlyList<FrameSample> frames)
    {
        var intervals = frames.Select(frame => frame.FrameTimeMs).OfType<double>().Where(value => value > 0).OrderDescending().ToArray();
        return (FramesPerSecond(intervals.Length, intervals.Sum()), Low(100), Low(1000));
        double? Low(int divisor)
        {
            var count = SlowestCount(intervals.Length, divisor);
            return FramesPerSecond(count, intervals.Take(count).Sum());
        }
    }

    internal static int SlowestCount(int total, int divisor) => total < divisor ? 0 : (total - 1) / divisor + 1;
    internal static double? FramesPerSecond(int count, double duration) => count > 0 && duration > 0 ? 1000d * count / duration : null;

    private bool Available() => OperatingSystem.IsWindows() && File.Exists(executable);

    private Identity? CurrentTarget()
    {
        uint foregroundPid = 0;
        if (mode == "foreground") GetWindowThreadProcessId(GetForegroundWindow(), out foregroundPid);
        var pid = mode == "manual" ? manualPid.GetValueOrDefault() : (int)foregroundPid;
        if (pid <= 0) return null;
        try
        {
            using var process = Process.GetProcessById(pid);
            return IdentityOf(process);
        }
        catch (ArgumentException) { return null; }
    }

    private Identity? IdentityOf(Process process)
    {
        try
        {
            if (process.HasExited || process.SessionId != windowsSession || ForegroundExceptions.Contains(process.ProcessName)) return null;
            return new Identity(process.Id, process.ProcessName, process.StartTime.ToUniversalTime().Ticks);
        }
        catch (Exception issue) when (issue is Win32Exception or InvalidOperationException or NotSupportedException) { return null; }
    }

    private void CollectFrames(Acquisition previous)
    {
        foreach (var frame in previous.Drain())
        {
            recent.Enqueue(frame);
            if (pending.Count < MaximumFrames) pending.Add(frame);
        }
    }

    private void FinishTarget()
    {
        if (acquisition is { } previous)
        {
            CollectFrames(previous);
            acquisition = null;
            cleanup = Task.Run(previous.Dispose);
        }
        recent.Clear();
    }

    public void Dispose()
    {
        Task? wait;
        lock (gate)
        {
            if (disposed) return;
            disposed = true;
            enabled = false;
            FinishTarget();
            wait = cleanup;
        }
        wait?.GetAwaiter().GetResult();
    }

    private sealed record Identity(int Pid, string Name, long StartTicks)
    {
        public long StartedAtMs => new DateTimeOffset(StartTicks, TimeSpan.Zero).ToUnixTimeMilliseconds();
    }

    private sealed class Acquisition : IDisposable
    {
        private readonly object gate = new();
        private readonly Queue<FrameSample> available = new();
        private readonly string executable;
        private readonly Identity target;
        private readonly long baseQpc;
        private readonly long baseUnixMs;
        private readonly string sessionName = "ADLINK-Monitor-" + Guid.NewGuid().ToString("N");
        private readonly Dictionary<string, string> chains = new(StringComparer.Ordinal);
        private readonly string chainPrefix = Guid.NewGuid().ToString("N")[..8];
        private PresentMonCsv? header;
        private string error = "";
        public Process Process { get; }
        public string Error { get { lock (gate) return error; } }

        private Acquisition(string executable, Identity target, TimeProvider clock)
        {
            this.executable = executable;
            this.target = target;
            baseQpc = Stopwatch.GetTimestamp();
            baseUnixMs = clock.GetUtcNow().ToUnixTimeMilliseconds();
            var start = StartInfo(executable, "--process_id", target.Pid.ToString(CultureInfo.InvariantCulture),
                "--output_stdout", "--no_console_stats", "--qpc_time", "--v2_metrics", "--no_track_input",
                "--track_frame_type", "--session_name", sessionName, "--terminate_on_proc_exit");
            start.RedirectStandardOutput = true;
            start.RedirectStandardError = true;
            Process = new Process { StartInfo = start };
            try
            {
                Process.OutputDataReceived += (_, line) => Handle(line.Data);
                Process.ErrorDataReceived += (_, line) =>
                {
                    if (string.IsNullOrWhiteSpace(line.Data)) return;
                    lock (gate) if (error.Length < 2_000) error += (error.Length == 0 ? "" : " ") + line.Data.Trim();
                };
                if (!Process.Start()) throw new InvalidOperationException("PresentMon could not start.");
                Process.BeginOutputReadLine();
                Process.BeginErrorReadLine();
            }
            catch
            {
                try { Dispose(); }
                catch (InvalidOperationException) { }
                throw;
            }
        }

        public static Acquisition Start(string executable, Identity target, TimeProvider clock) => new(executable, target, clock);

        private void Handle(string? line)
        {
            if (string.IsNullOrWhiteSpace(line)) return;
            lock (gate)
            {
                if (header is null)
                {
                    header = PresentMonCsv.ParseHeader(line);
                    return;
                }
                if (header.ParseFrame(line, target.Pid, baseQpc, baseUnixMs, Stopwatch.Frequency) is not { } frame) return;
                if (!chains.TryGetValue(frame.SwapChain, out var alias))
                    chains[frame.SwapChain] = alias = $"{chainPrefix}-{chains.Count + 1}";
                if (available.Count >= MaximumFrames) available.Dequeue();
                available.Enqueue(frame with { TargetStartedAtMs = target.StartedAtMs, SwapChain = alias });
            }
        }

        public FrameSample[] Drain()
        {
            lock (gate)
            {
                var frames = available.ToArray();
                available.Clear();
                return frames;
            }
        }

        public void Dispose()
        {
            try
            {
                if (!Process.HasExited)
                {
                    using var stop = System.Diagnostics.Process.Start(StartInfo(executable, "--terminate_existing_session", "--session_name", sessionName));
                    if (stop is not null && !stop.WaitForExit(1_000)) stop.Kill();
                    if (!Process.WaitForExit(1_000)) Process.Kill();
                }
            }
            catch (Exception issue) when (issue is Win32Exception or InvalidOperationException)
            {
                try { if (!Process.HasExited) Process.Kill(); }
                catch (Exception failure) when (failure is Win32Exception or InvalidOperationException) { }
            }
            finally { Process.Dispose(); }
        }

        private static ProcessStartInfo StartInfo(string executable, params string[] flags)
        {
            // Redirect even cleanup stdout/stderr so the NDJSON protocol exclusively owns stdout.
            var info = new ProcessStartInfo(executable) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
            foreach (var flag in flags) info.ArgumentList.Add(flag);
            return info;
        }
    }

    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);
}

public sealed class PresentMonCsv
{
    private readonly string[] fields;
    private readonly int application;
    private readonly int pid;
    private readonly int swapChain;
    private readonly int qpc;
    private readonly int displayedTime;
    private readonly int cpuFrameTime;
    private readonly int frameType;
    private readonly int animationError;
    private readonly int gpuBusy;
    private readonly int displayLatency;

    private PresentMonCsv(string[] fields)
    {
        this.fields = fields;
        application = Index("Application");
        pid = Index("ProcessID");
        swapChain = Index("SwapChainAddress");
        qpc = Index("CPUStartQPC");
        displayedTime = Index("DisplayedTime");
        cpuFrameTime = Index("FrameTime", "CPUFrameTime");
        frameType = Index("FrameType");
        animationError = Index("AnimationError", "MsAnimationError");
        gpuBusy = Index("GPUBusy", "MsGPUBusy");
        displayLatency = Index("DisplayLatency");
    }

    public static PresentMonCsv? ParseHeader(string line)
    {
        var fields = Split(line.TrimStart('\uFEFF'));
        var header = new PresentMonCsv(fields);
        return header.application == 0 && header.pid == 1 && header.swapChain == 2 &&
            header.qpc >= 0 && header.displayedTime >= 0 ? header : null;
    }

    public FrameSample? ParseFrame(string line, int targetPid, long baseQpc, long baseUnixMs, long frequency)
    {
        var values = Split(line);
        if (values.Length < fields.Length) return null;
        if (values.Length > fields.Length)
        {
            // The pinned console prints the first field without CSV quoting.
            var nameFields = values.Length - fields.Length + 1;
            values = [string.Join(',', values.Take(nameFields)), .. values.Skip(nameFields)];
        }
        if (!int.TryParse(values[pid], NumberStyles.None, CultureInfo.InvariantCulture, out var process)
            || process != targetPid || !long.TryParse(values[qpc], NumberStyles.None, CultureInfo.InvariantCulture, out var timestamp)
            || string.IsNullOrWhiteSpace(values[swapChain])) return null;
        var delta = (timestamp - (double)baseQpc) * 1000 / frequency;
        var actual = baseUnixMs + (long)Math.Round(delta);
        var interval = Numeric(displayedTime);
        return new FrameSample(actual, timestamp, process, Path.GetFileName(values[application]), 0, values[swapChain],
            interval is > 0 ? interval : null, Numeric(cpuFrameTime), Text(frameType), Numeric(animationError), Numeric(gpuBusy), Numeric(displayLatency));
        string? Text(int index) => index >= 0 && values[index] is { Length: > 0 } value && value is not ("NA" or "Unknown") ? value : null;
        double? Numeric(int index) => double.TryParse(Text(index), NumberStyles.Float, CultureInfo.InvariantCulture, out var result) && double.IsFinite(result) ? result : null;
    }

    private int Index(params string[] names) => Array.FindIndex(fields, field => names.Contains(field, StringComparer.Ordinal));

    private static string[] Split(string line)
    {
        if (!line.Contains('"')) return line.Split(',');
        var values = new List<string>();
        var field = new StringBuilder();
        var quoted = false;
        for (var index = 0; index < line.Length; index++)
        {
            var character = line[index];
            if (character == '"')
            {
                if (quoted && index + 1 < line.Length && line[index + 1] == '"') { field.Append('"'); index++; }
                else quoted = !quoted;
            }
            else if (character == ',' && !quoted) { values.Add(field.ToString()); field.Clear(); }
            else field.Append(character);
        }
        values.Add(field.ToString());
        return values.ToArray();
    }
}
