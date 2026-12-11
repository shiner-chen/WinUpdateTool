namespace Adlink.Stress;

internal sealed class RunController : IAsyncDisposable
{
    private readonly RunStore store;
    private readonly IReadOnlyDictionary<string, IWorkload> workloads;
    private readonly TimeProvider clock;
    private readonly string mutexName;
    private readonly string? reportDirectory;
    private readonly TelemetryClient? telemetry;
    private readonly HardwareEventCollector? hardwareEvents;
    private readonly object gate = new();
    private readonly Dictionary<Guid, (StressPlan Plan, long Timestamp)> previews = [];
    private StressRun? current;
    private Task run = Task.CompletedTask;
    private RunningPhase? active;
    private long started;
    private bool stop;
    private bool disposed;

    internal RunController(RunStore store, IReadOnlyDictionary<string, IWorkload> workloads, TimeProvider clock, string mutexName, string? reportDirectory = null, TelemetryClient? telemetry = null, HardwareEventCollector? hardwareEvents = null)
    {
        this.store = store;
        this.workloads = workloads;
        this.clock = clock;
        this.mutexName = mutexName;
        this.reportDirectory = reportDirectory;
        this.telemetry = telemetry;
        this.hardwareEvents = hardwareEvents;
        using var lease = RunLease.TryAcquire(mutexName);
        current = lease is null ? store.Current() : store.Recover(clock.GetUtcNow());
    }

    internal StressRun? Current
    {
        get
        {
            lock (gate)
            {
                if (run.IsCompleted) return store.Current();
                if (current is null || current.FinishedAt is not null) return current;
                return WithProgress();
            }
        }
    }

    internal IReadOnlyList<StressRun> History() => store.History();

    internal RunDetails Details(Guid runId)
    {
        var snapshot = Current;
        if (snapshot?.RunId != runId) snapshot = store.Read(runId);
        if (snapshot?.RunId != runId) throw new StressException("run_not_found", "找不到该次压力测试。");
        return store.Details(snapshot);
    }

    internal async Task<string> ReportAsync(Guid runId, string format)
    {
        var snapshot = store.Read(runId);
        if (snapshot?.FinishedAt is null || snapshot.RunId != runId)
            throw new StressException("run_not_found", "The completed stress run was not found.");
        Task? finalizing;
        lock (gate) finalizing = current?.RunId == runId && !run.IsCompleted ? run : null;
        if (finalizing is not null)
        {
            await finalizing;
            snapshot = store.Read(runId) ?? snapshot;
        }
        return StressReport.Render(snapshot, format);
    }

    internal async Task<string> ExportAsync(Guid runId, string format)
    {
        if (reportDirectory is null) throw new StressException("export_failed", "压力测试报告目录不可用。");
        string content = await ReportAsync(runId, format);
        try { return StressReport.Save(runId, format, content, reportDirectory); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            throw new StressException("export_failed", $"无法保存报告到 {reportDirectory}。{error.Message}");
        }
    }

    internal string OpenReportDirectory()
    {
        if (!OperatingSystem.IsWindows() || reportDirectory is null)
            throw new StressException("open_report_directory_failed", "当前环境无法打开压力测试报告目录。");
        try
        {
            var directory = Directory.CreateDirectory(reportDirectory);
            using var explorer = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo
            {
                FileName = directory.FullName,
                Verb = "open",
                UseShellExecute = true,
            });
            return directory.FullName;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.ComponentModel.Win32Exception or ArgumentException)
        {
            throw new StressException("open_report_directory_failed", $"无法打开报告目录 {reportDirectory}。{error.Message}");
        }
    }

    internal async ValueTask<IReadOnlyDictionary<string, WorkloadCapability>> CapabilitiesAsync(CancellationToken token)
    {
        var configuration = new StressConfig(StressConfig.TestOrder, 5, 1, Gpu: new(Renderer: "vulkan")).Validate();
        var result = new Dictionary<string, WorkloadCapability>();
        var request = new PhaseRequest("", configuration);
        foreach (var test in configuration.Tests) result.Add(test, await ProbeAsync(request with { Test = test }, token));
        return result;
    }

    internal async Task<StressPlan> PreviewAsync(StressConfig configuration, CancellationToken token = default)
    {
        configuration = configuration.Validate();
        var tests = configuration.Tests.OrderBy(test => Array.IndexOf(StressConfig.TestOrder, test)).ToArray();
        var capabilities = new Dictionary<string, WorkloadCapability>();
        var request = new PhaseRequest("", configuration);
        foreach (var test in tests) capabilities.Add(test, await ProbeAsync(request with { Test = test }, token));
        var phases = Enumerable.Range(1, configuration.Cycles)
            .SelectMany(cycle => tests.Select(test => new PhasePlan(Guid.NewGuid(), cycle, test, capabilities[test]))).ToArray();
        var plan = new StressPlan(Guid.NewGuid(), configuration, phases.Length * configuration.DurationMin * 60,
            phases, phases.Where(phase => !phase.Capability.Available).ToArray());
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(disposed, this);
            foreach (var old in previews.Where(pair => Expired(pair.Value.Timestamp)).Select(pair => pair.Key).ToArray()) previews.Remove(old);
            if (previews.Count >= 32) previews.Remove(previews.Keys.First());
            previews.Add(plan.PlanId, (plan, clock.GetTimestamp()));
        }
        return plan;
    }

    internal async Task<StressRun> StartAsync(Guid planId, bool acceptUnavailable, CancellationToken token = default)
    {
        StressPlan plan;
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(disposed, this);
            plan = GetPlan(planId);
            if (!run.IsCompleted) throw Busy();
        }
        var request = new PhaseRequest("", plan.Configuration);
        foreach (var phase in plan.Phases.DistinctBy(phase => phase.Test))
        {
            if (await ProbeAsync(request with { Test = phase.Test }, token) != phase.Capability)
                throw new StressException("stale_plan", "Workload capabilities have changed. Preview again.");
        }
        lock (gate)
        {
            token.ThrowIfCancellationRequested();
            ObjectDisposedException.ThrowIf(disposed, this);
            if (!run.IsCompleted) throw Busy();
            GetPlan(planId);
            if ((!acceptUnavailable && plan.Unavailable.Count > 0) || plan.Phases.Count == plan.Unavailable.Count)
                throw new StressException("unavailable", "The plan contains unavailable workloads.");
            var lease = RunLease.TryAcquire(mutexName, keepAwake: true) ?? throw Busy();
            try
            {
                var now = clock.GetUtcNow();
                store.Recover(now);
                current = new(Guid.NewGuid(), "starting", plan.Configuration, plan.EstimatedSeconds,
                    plan.Phases.Select(phase => new PhaseResult(phase.PhaseId, phase.Cycle, phase.Test,
                        phase.Capability.Available ? "queued" : "skipped", phase.Capability.Reason,
                        EngineVersion: phase.Capability.Version, DeviceName: phase.Capability.DeviceName)).ToArray(), null, now);
                store.Save(current);
                started = clock.GetTimestamp();
                stop = false;
                previews.Remove(planId);
                run = Task.Run(() => ExecuteAsync(plan, lease));
                return current;
            }
            catch { lease.Dispose(); throw; }
        }
    }

    private StressPlan GetPlan(Guid id) => previews.TryGetValue(id, out var preview) && !Expired(preview.Timestamp)
        ? preview.Plan : throw new StressException("stale_plan", "Preview the plan again before starting.");
    private bool Expired(long timestamp) => clock.GetElapsedTime(timestamp) >= TimeSpan.FromMinutes(2);
    private static StressException Busy() => new("busy", "A stress run already holds the machine lock.");

    private ValueTask<WorkloadCapability> ProbeAsync(PhaseRequest request, CancellationToken token) =>
        workloads.TryGetValue(request.Test, out var workload) ? workload.ProbeAsync(request, token)
            : ValueTask.FromResult(new WorkloadCapability(false, "workload_unavailable"));

    internal StressRun? Skip(Guid runId, Guid phaseId)
    {
        lock (gate)
        {
            if (current?.RunId == runId && !stop && active?.Plan.PhaseId == phaseId && active.Request == PhaseRequestKind.None)
            {
                active.Request = PhaseRequestKind.Skip;
                active.Cancel();
            }
            return Current;
        }
    }

    internal StressRun? Stop(Guid runId, bool deferAutoExport = false)
    {
        lock (gate)
        {
            if (current?.RunId == runId && current.FinishedAt is null && !run.IsCompleted && !stop)
            {
                stop = true;
                active?.Cancel();
                current = current with { State = "stopping", ReportExportDeferred = deferAutoExport };
                store.Save(WithProgress());
            }
            return Current;
        }
    }

    internal Task WaitAsync() { lock (gate) return run; }

    private async Task ExecuteAsync(StressPlan plan, RunLease lease)
    {
        using var finished = new CancellationTokenSource();
        Guid runId = current!.RunId;
        var observation = telemetry?.ObserveAsync(runId, sample => RecordTelemetry(runId, sample), finished.Token);
        string reason = "completed";
        try
        {
            foreach (var phase in plan.Phases.Where(phase => phase.Capability.Available))
            {
                if (await ExecutePhaseAsync(phase, plan.Configuration) is not { } state) break;
                if (state == "failed" && plan.Configuration.StopOnFail)
                {
                    reason = "first_failure";
                    break;
                }
            }
            lock (gate) Finish("completed", stop ? "stopped" : reason);
        }
        catch (Exception error)
        {
            Console.Error.WriteLine(error);
            lock (gate) Finish("interrupted", "controller_error");
        }
        finally
        {
            try
            {
                await finished.CancelAsync();
                if (observation is not null) await observation;
                if (current is { FinishedAt: not null } completed && hardwareEvents is not null)
                {
                    var evidence = await hardwareEvents.CollectAsync(completed);
                    lock (gate)
                    {
                        current = completed with { HardwareEvents = evidence };
                        store.Save(current);
                    }
                }
                if (plan.Configuration.AutoExport && reportDirectory is not null && current is { FinishedAt: not null, ReportExportDeferred: false } snapshot)
                {
                    try { StressReport.Export(snapshot, reportDirectory); }
                    catch (Exception error) when (error is IOException or UnauthorizedAccessException)
                    {
                        Console.Error.WriteLine(error.Message);
                        lock (gate)
                        {
                            current = snapshot with { ReportError = error.Message };
                            store.Save(current);
                        }
                    }
                }
            }
            finally { lease.Dispose(); }
        }
    }

    private void RecordTelemetry(Guid runId, TelemetryObservation sample)
    {
        lock (gate)
        {
            if (current?.RunId != runId || active is not { } phase) return;
            try { store.AppendTelemetry(runId, phase.Plan.PhaseId, clock.GetUtcNow(), sample); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            { Console.Error.WriteLine(error.Message); }
        }
    }

    private async Task<string?> ExecutePhaseAsync(PhasePlan phase, StressConfig config)
    {
        var duration = TimeSpan.FromMinutes(config.DurationMin);
        using var running = new RunningPhase(phase, clock.GetTimestamp());
        using var timer = clock.CreateTimer(_ =>
        {
            lock (gate)
            {
                if (active != running) return;
                if (running.Request == PhaseRequestKind.None) running.Request = PhaseRequestKind.Deadline;
                running.Cancel();
            }
        }, null, duration, Timeout.InfiniteTimeSpan);
        lock (gate)
        {
            if (stop) return null;
            active = running;
            UpdatePhase(phase.PhaseId, result => result with { State = "running", StartedAt = clock.GetUtcNow() });
            current = current! with { State = "running", CurrentPhaseId = phase.PhaseId };
            store.Save(WithProgress());
        }

        var deadline = running.Started + (long)(duration.TotalSeconds * clock.TimestampFrequency);
        try
        {
            await workloads[phase.Test].RunAsync(new(phase.PhaseId, new(phase.Test, config), deadline, duration,
                phase.Test == "disk" ? Math.Max(0, long.Parse(config.DiskCapBytes) - current!.Phases.Sum(item => item.BytesWritten)) : null),
                evidence => Record(running, config, evidence), running.Cancellation.Token);
        }
        catch (OperationCanceledException) when (running.Cancellation.IsCancellationRequested) { }
        catch (Exception error)
        {
            await Record(running, config, new("error", Message: error.Message));
        }

        lock (gate)
        {
            string state;
            string? reason;
            if (stop) (state, reason) = ("interrupted", "stopped");
            else if (running.Errors > 0) (state, reason) = ("failed", running.ErrorMessage ?? running.Message ?? "workload_error");
            else if (running.Request == PhaseRequestKind.Skip) (state, reason) = ("skipped", "user_skipped");
            else if (!running.Done) (state, reason) = ("unknown", "missing_completion");

            else if (running.Outcome == "partial") (state, reason) = ("partial", running.Message ?? "partial_coverage");
            else if (running.Verified == 0) (state, reason) = ("unknown", "no_verified_work");
            else if (running.Request != PhaseRequestKind.Deadline && clock.GetElapsedTime(running.Started) < duration)
                (state, reason) = ("partial", "ended_before_deadline");
            else (state, reason) = ("passed", null);
            UpdatePhase(phase.PhaseId, result => result with { State = state, Reason = reason,
                ElapsedSeconds = clock.GetElapsedTime(running.Started).TotalSeconds, FinishedAt = clock.GetUtcNow() });
            active = null;
            current = current! with { CurrentPhaseId = null };
            store.Save(WithProgress());
            return state;
        }
    }

    private ValueTask Record(RunningPhase running, StressConfig config, WorkloadEvent evidence)
    {
        lock (gate)
        {
            if (active != running || running.Done) return ValueTask.CompletedTask;
            if (evidence.Type is not ("device_ready" or "stats" or "error" or "done" or "load_changed" or "renderer_changed" or "renderer_result") || evidence.Errors < 0 || evidence.Verified < 0)
                throw new InvalidDataException("Invalid workload evidence.");
            running.Verified = Math.Max(running.Verified, evidence.Verified);
            running.Errors = Math.Max(running.Errors, evidence.Type == "error" || evidence.Outcome == "failed" ? Math.Max(1, evidence.Errors) : evidence.Errors);
            running.Done = evidence.Type == "done";
            if (evidence.Message is not null)
            {
                running.Message = evidence.Message;
                if (evidence.Type == "error" || evidence.Outcome == "failed") running.ErrorMessage = evidence.Message;
            }
            if (running.Done) running.Outcome = evidence.Outcome;
            UpdatePhase(running.Plan.PhaseId, result => result with { Verified = running.Verified, Errors = running.Errors,
                BytesWritten = Math.Max(result.BytesWritten, evidence.BytesWritten),
                BytesVerified = Math.Max(result.BytesVerified, evidence.BytesVerified),
                WriteBytesPerSecond = evidence.WriteBytesPerSecond ?? result.WriteBytesPerSecond,
                ReadBytesPerSecond = evidence.ReadBytesPerSecond ?? result.ReadBytesPerSecond,
                GpuGraphics = evidence.GpuGraphics ?? result.GpuGraphics,
                GpuRenderers = evidence.GpuRenderers ?? result.GpuRenderers,
                Metrics = result.Metrics?.Update(evidence.Metrics) ?? evidence.Metrics });
            long now = clock.GetTimestamp();
            if (evidence.Type != "stats" || clock.GetElapsedTime(running.LastSaved, now) >= TimeSpan.FromSeconds(5))
            {
                store.Append(current!, running.Plan.PhaseId, clock.GetUtcNow(), evidence);
                store.Save(WithProgress());
                running.LastSaved = now;
            }
            if (running.Errors > 0 && config.StopOnFail) running.Cancel();
        }
        return ValueTask.CompletedTask;
    }

    private void UpdatePhase(Guid id, Func<PhaseResult, PhaseResult> change) => current = current! with
    {
        Phases = current.Phases.Select(phase => phase.PhaseId == id ? change(phase) : phase).ToArray(),
    };

    private StressRun WithProgress()
    {
        var snapshot = current! with { ElapsedSeconds = clock.GetElapsedTime(started).TotalSeconds };
        if (active is not { } running) return snapshot;
        var elapsed = clock.GetElapsedTime(running.Started).TotalSeconds;
        return snapshot with { Phases = snapshot.Phases.Select(phase => phase.PhaseId == running.Plan.PhaseId
            ? phase with { ElapsedSeconds = elapsed } : phase).ToArray() };
    }

    private void Finish(string state, string reason)
    {
        var now = clock.GetUtcNow();
        current = WithProgress() with { State = state, Reason = reason, FinishedAt = now, CurrentPhaseId = null,
            Phases = current!.Phases.Select(phase => phase.State switch
            {
                "queued" => phase with { State = "skipped", Reason = "not_run", FinishedAt = now },
                "running" => phase with { State = "interrupted", Reason = reason, FinishedAt = now },
                _ => phase,
            }).ToArray() };
        active = null;
        store.Save(current);
    }

    public async ValueTask DisposeAsync()
    {
        lock (gate)
        {
            if (disposed) return;
            disposed = true;
            if (current is { } snapshot) Stop(snapshot.RunId);
        }
        await WaitAsync();
    }

    private enum PhaseRequestKind { None, Deadline, Skip }

    private sealed class RunningPhase(PhasePlan plan, long started) : IDisposable
    {
        internal PhasePlan Plan { get; } = plan;
        internal long Started { get; } = started;
        internal long LastSaved { get; set; } = started;
        internal CancellationTokenSource Cancellation { get; } = new();
        internal long Verified { get; set; }
        internal long Errors { get; set; }
        internal bool Done { get; set; }
        internal string? Message { get; set; }
        internal string? Outcome { get; set; }
        internal string? ErrorMessage { get; set; }
        internal PhaseRequestKind Request { get; set; }
        internal void Cancel() => _ = Cancellation.CancelAsync();
        public void Dispose() => Cancellation.Dispose();
    }
}
