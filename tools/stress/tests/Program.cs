using Adlink.Stress;

string directory = Path.Combine(Path.GetTempPath(), "adlink-stress-tests-" + Guid.NewGuid());
string mutexName = "AdlinkStressTests-" + Guid.NewGuid();
try
{
    var clock = new TestClock();
    var cpu = new TestWorkload();
    var workloads = new Dictionary<string, IWorkload> { ["cpu"] = cpu };
    var store = new RunStore(directory);
    string reports = Path.Combine(directory, "reports");
    await using var controller = new RunController(store, workloads, clock, mutexName, reports);
    var config = new StressConfig(["gpu", "cpu"], 5, 2);
    var plan = await controller.PreviewAsync(config);
    Check(plan.EstimatedSeconds == 1200, "Estimated duration includes all requested phases");
    Check(plan.Phases.Select(phase => (phase.Cycle, phase.Test)).SequenceEqual([(1,"cpu"),(1,"gpu"),(2,"cpu"),(2,"gpu")]), "Canonical test order per cycle");
    Check(plan.Unavailable.Count == 2, "Unavailable phases are explicit");
    await Reject(() => controller.StartAsync(plan.PlanId, false), "unavailable");
    await Reject(() => controller.PreviewAsync(new(["missing"], 5, 1)), "invalid_config");
    clock.Advance(TimeSpan.FromMinutes(3));
    await Reject(() => controller.StartAsync(plan.PlanId, true), "stale_plan");
    plan = await controller.PreviewAsync(config);
    var start = await controller.StartAsync(plan.PlanId, true);
    var first = await cpu.WaitForPhaseAsync();
    await using (var competing = new RunController(store, workloads, clock, mutexName))
    {
        var competingPlan = await competing.PreviewAsync(config);
        await Reject(() => competing.StartAsync(competingPlan.PlanId, true), "busy");
    }
    controller.Skip(start.RunId, first.PhaseId);
    var second = await cpu.WaitForPhaseAsync();
    await cpu.ReportAsync(new("load_changed", Metrics: new(TransientState: "active", TransientCycles: 1)));
    await cpu.ReportAsync(new("renderer_changed", GpuRenderers: [new("opengl", "running")]));
    Check(controller.Current?.Phases[2] is { Metrics.TransientCycles: 1, GpuRenderers.Count: 1 },
        "The normal controller accepts and persists load and renderer transitions.");
    controller.Skip(start.RunId, first.PhaseId);
    Check(controller.Current?.CurrentPhaseId == second.PhaseId, "An old skip cannot advance a later phase");
    controller.Stop(start.RunId);
    await controller.WaitAsync().WaitAsync(TimeSpan.FromSeconds(5));
    var final = controller.Current!;
    Check(final.State == "completed" && final.Reason == "stopped", "Manual stop is recorded");
    Check(final.Phases.Select(phase => phase.State).SequenceEqual(["skipped", "skipped", "interrupted", "skipped"]), "Stopped and unavailable phases stay distinct");
    Check(store.Read(start.RunId)?.Reason == final.Reason, "Run is finalized on disk");

    Check(File.Exists(Path.Combine(reports, $"stress-{final.RunId:D}.html")), "Existing stop callers retain configured auto-export.");
    var manualPlan = await controller.PreviewAsync(new(["cpu"], 5, 1, AutoExport: true));
    var manualRun = await controller.StartAsync(manualPlan.PlanId, false);
    await cpu.WaitForPhaseAsync();
    controller.Stop(manualRun.RunId, deferAutoExport: true);
    controller.Stop(manualRun.RunId);
    await controller.WaitAsync().WaitAsync(TimeSpan.FromSeconds(5));
    Check(store.Read(manualRun.RunId) is { Reason: "stopped", ReportExportDeferred: true }, "Deferring export still saves the stopped run.");
    Check(!Directory.EnumerateFiles(reports, $"stress-{manualRun.RunId:D}.*").Any(), "A deferred stop writes no report before the user chooses.");

    if (OperatingSystem.IsWindows())
    {
        var obstructedDirectory = Path.Combine(directory, "reports-file");
        File.WriteAllText(obstructedDirectory, "Existing file");
        await using var obstructed = new RunController(store, workloads, clock, mutexName, obstructedDirectory);
        await Reject(() => Task.FromResult(obstructed.OpenReportDirectory()), "open_report_directory_failed");
        Check(File.ReadAllText(obstructedDirectory) == "Existing file", "Opening a report folder leaves an existing file at that path intact.");
    }

    var details = controller.Details(final.RunId);
    Check(details.Events.Any(item => item.PhaseId == first.PhaseId && item.Evidence.Type == "device_ready"),
        "Details read the saved events for a completed run.");
    Check(details.Series.Count == 0, "Older runs with no telemetry remain readable.");
    var reading = System.Text.Json.JsonSerializer.SerializeToElement(new
        { metric_id = "cpu_usage", device_id = "cpu", status = "read", value = 0, unit = "%", source = "fixture" });
    var stamp = final.Phases[0].StartedAt!.Value;
    store.AppendTelemetry(final.RunId, first.PhaseId, stamp, new(stamp.ToUnixTimeMilliseconds(), [reading], null));
    await File.AppendAllTextAsync(Path.Combine(directory, $"{final.RunId:D}.telemetry.ndjson"), "{");
    Check(controller.Details(final.RunId).Series.Single().Samples.Single().Value == 0, "Details preserve zero and tolerate a partial final line.");
    await Reject(() => Task.FromResult(controller.Details(Guid.NewGuid())), "run_not_found");
    var single = await controller.PreviewAsync(new(["cpu"], 5, 2));
    await controller.StartAsync(single.PlanId, false);
    await cpu.WaitForPhaseAsync();
    await cpu.ReportAsync(new("error", Message: "fixture failure"));
    await controller.WaitAsync().WaitAsync(TimeSpan.FromSeconds(5));
    Check(controller.Current!.Phases.Select(phase => phase.State).SequenceEqual(["failed", "skipped"]), "Stop-on-error ends the whole run");

    single = await controller.PreviewAsync(new(["cpu"], 5, 1));
    await controller.StartAsync(single.PlanId, false);
    await cpu.WaitForPhaseAsync();
    clock.Advance(TimeSpan.FromMinutes(5));
    await controller.WaitAsync().WaitAsync(TimeSpan.FromSeconds(5));
    Check(controller.Current!.Phases[0].State == "passed" && controller.Current.ElapsedSeconds == 300, "Deadline uses the monotonic clock and final evidence");

    single = await controller.PreviewAsync(new(["cpu"], 5, 1));
    Check(File.Exists(Path.Combine(reports, $"stress-{controller.Current!.RunId:D}.html")), "A natural finish still obeys auto-export after a deferred stop.");
    cpu.Result = new("done", Verified: 0);
    await controller.StartAsync(single.PlanId, false);
    await cpu.WaitForPhaseAsync();
    clock.Advance(TimeSpan.FromMinutes(5));
    await controller.WaitAsync().WaitAsync(TimeSpan.FromSeconds(5));
    Check(controller.Current!.Phases[0].State == "unknown", "Zero verified work cannot pass");

    var interrupted = final with { RunId = Guid.NewGuid(), State = "running", CurrentPhaseId = second.PhaseId,
        Phases = final.Phases.Select(phase => phase.PhaseId == second.PhaseId ? phase with { State = "running" } : phase).ToArray() };
    store.Save(interrupted);
    await using var recovered = new RunController(store, workloads, clock, mutexName);
    Check(recovered.Current?.State == "interrupted" && recovered.Current.Phases[2].State == "interrupted", "An unfinished checkpoint is recovered");
    var gpu = new GpuWorkload(Path.Combine(directory, "tools"));
    var noPlugin = await gpu.ProbeAsync(new("gpu", new StressConfig(["gpu"], 5, 1, Gpu: new(Renderer: "vulkan"))), default);
    if (OperatingSystem.IsWindows() && System.Runtime.InteropServices.RuntimeInformation.ProcessArchitecture == System.Runtime.InteropServices.Architecture.X64)
        Check(noPlugin.Reason == "gpu_helper_missing", "A missing helper has its own availability reason");
    Check(GpuWorkload.ReadDevices("{\"event\":\"gpu\",\"index\":0,\"name\":\"Intel UHD\"}").Single().Name == "Intel UHD", "GPU inventory reports the device");
    Check(GpuWorkload.ReadDevices("").Count == 0, "An empty GPU inventory stays distinct from a missing helper");
    Check(GpuWorkload.ReadResult("{\"event\":\"device_lost\"}")?.Outcome == "failed", "Device loss fails a running phase");
    Check(GpuWorkload.ReadResult("{\"event\":\"done\",\"frames\":25,\"checks\":2,\"errors\":0}")?.Verified == 2, "Only actual validation checks count as verified work");
    var diskFolder = Path.Combine(directory, "disk");
    var disk = new DiskWorkload(diskFolder, () => 8 * 1024 * 1024, 1024 * 1024);
    var diskEvents = new List<WorkloadEvent>();
    await disk.RunAsync(new(Guid.NewGuid(), new("disk", new(["disk"], 5, 1)), long.MaxValue, TimeSpan.FromMinutes(5), 2_900_000),
        evidence => { diskEvents.Add(evidence); return ValueTask.CompletedTask; }, default);
    Check(diskEvents.Last() is { Type: "done", Outcome: "partial", Verified: 2, BytesWritten: 2_097_152, BytesVerified: 2_097_152 },
        "The disk stage cannot begin a block that exceeds the remaining run budget");
    Check(!Directory.EnumerateFiles(diskFolder).Any(), "A finished disk stage removes its own data file");
    var lowSpace = new DiskWorkload(diskFolder, () => 900_000, 1024 * 1024);
    Check(!(await lowSpace.ProbeAsync(new("disk", new(["disk"], 5, 1)), default)).Available,
        "Low space is reported before allocating a disk file");
    Check(store.History().Any(item => item.RunId == start.RunId), "History includes earlier persisted runs");
    Check(store.History().Select(item => item.StartedAt).SequenceEqual(store.History().Select(item => item.StartedAt).OrderDescending()), "History is newest first");
    var report = StressReport.Render(final with { Reason = "<unsafe>&" }, "html");
    Check(report.Contains("&lt;unsafe&gt;&amp;") && !report.Contains("<unsafe>"), "HTML escapes captured evidence");
    Check(StressReport.Render(final, "txt").Contains(final.RunId.ToString()), "Text identifies the same run");
    var vram = new VramEvidence("Intel(R) UHD Graphics 730", 1);
    Check(vram.Read("1 iteration. Passed 0.2642 seconds written:1.5GB 18.4GB/sec checked:3.0GB 16.4GB/sec") is null,
        "VRAM work before a confirmed device does not count");
    Check(vram.Read("Standard 5-minute test of 1: Bus=0x00:00 DevId=0x4692 4GB Intel(R) UHD Graphics 730")?.Type == "device_ready",
        "VRAM verifies the actual device and label");
    string sample = "6 iteration. Passed 1.2154 seconds written:7.5GB 20.6GB/sec checked:15.0GB 17.6GB/sec";
    Check(vram.Read(sample) is { Verified: 6, BytesVerified: 15_000_000_000 }, "VRAM parses completed iterations and checked bytes");
    Check(vram.Read(sample) is null, "Duplicate VRAM iterations are ignored");
    Check(vram.Read("Error found.")?.Type == "error", "VRAM corruption is reported");
    Check(new VramEvidence("Other GPU", 1).Read("Standard 5-minute test of 1: Bus=0x00:00 DevId=0x4692 4GB Intel(R) UHD Graphics 730")?.Type == "error",
        "VRAM rejects an unexpected device");
    var cpuSide = new TestWorkload { Result = new("done", Verified: 40) };
    var gpuSide = new TestWorkload { Result = new("done", Verified: 2) };
    var combined = new CombinedWorkload(cpuSide, gpuSide, TimeProvider.System);
    var combinedEvents = new System.Collections.Concurrent.ConcurrentQueue<WorkloadEvent>();
    using var cancelPower = new CancellationTokenSource();
    var powerRun = combined.RunAsync(new(Guid.NewGuid(), new("power", new(["power"], 5, 1)), long.MaxValue, TimeSpan.FromMinutes(5)),
        evidence => { combinedEvents.Enqueue(evidence); return ValueTask.CompletedTask; }, cancelPower.Token);
    var cpuRequest = await cpuSide.WaitForPhaseAsync();
    var gpuRequest = await gpuSide.WaitForPhaseAsync();
    Check(cpuRequest.Request.Test == "fma" && gpuRequest.Request.Test == "gpu", "Power starts both workloads simultaneously");
    await cpuSide.ReportAsync(new("stats", 40));
    Check(!combinedEvents.Any(item => item.Verified > 0), "Power requires verified work on both sides");
    await gpuSide.ReportAsync(new("stats", 2));
    Check(combinedEvents.Any(item => item.Verified == 2), "Power preserves evidence after both sides report work");
    cancelPower.Cancel();
    await powerRun.WaitAsync(TimeSpan.FromSeconds(5));
    Check(combinedEvents.Last() is { Type: "done", Verified: 2 }, "Power stops both workloads and preserves final evidence");
    using var telemetryFixture = System.Text.Json.JsonDocument.Parse("""
        {"success":true,"data":{"sampled_at_ms":1000,"readings":[
          {"metric_id":"cpu_power","status":"read","value":12},
          {"metric_id":"gpu_temperature","status":"unavailable","value":null},
          {"metric_id":"fan","status":"read","value":1400}]}}
        """);
    var telemetry = TelemetryClient.Observation(telemetryFixture.RootElement);
    Check(telemetry.SampledAtMs == 1000 && telemetry.Readings.Length == 2, "Stress captures the relevant measurements and their availability");
    Check(TelemetryClient.Create("https://example.test/") is null, "Stress telemetry accepts only its local monitor endpoint");
    var phaseStart = DateTimeOffset.UnixEpoch.AddSeconds(10);
    var timedPhase = final.Phases[0] with { StartedAt = phaseStart, FinishedAt = phaseStart.AddSeconds(1) };
    var before = new HardwareEvent(phaseStart.AddTicks(-1), "Display", 4101, 1, "warning");
    var at = before with { At = phaseStart, RecordId = 2 };
    var after = before with { At = phaseStart.AddSeconds(1), RecordId = 3 };
    var assignment = HardwareEventCollector.Assign([timedPhase], [before, at, after]);
    Check(assignment[0].PhaseId is null && assignment[1].PhaseId == timedPhase.PhaseId && assignment[2].PhaseId is null,
        "Hardware events use an exact half-open stage interval");
    var gpuOptions = new GpuOptions(Renderer: "dx12", RayTracing: true);
    Check(GpuWorkload.Arguments(gpuOptions, 0, 4).SequenceEqual(["--mode", "game", "--api", "dx12", "--rt", "auto", "--device", "0", "--duration", "4"]),
        "The selected renderer and ray-tracing preference reach the helper");
    var gpuDevice = new GpuWorkload.Device(0, "Intel UHD");
    var rayFallback = GpuWorkload.ReadDevice("""{"event":"device","api":"vulkan","name":"Intel UHD","rt":false,"rt_note":"rt unavailable"}""", gpuDevice, "vulkan");
    Check(rayFallback.GpuGraphics is { Renderer: "vulkan", RayTracing: false, RayTracingNote: "rt unavailable" },
        "Reports distinguish actual GPU ray tracing from the requested setting");
    var gpuStats = GpuWorkload.ReadResult("""{"event":"status","checks":1,"errors":0,"fps":0,"layers":2}""");
    Check(gpuStats?.Metrics is { FramesPerSecond: 0, RenderLayers: 2 }, "GPU detail reads real renderer statistics.");
    Check(new TransientOptions(2, "asymmetric").IdleSeconds == 4 && new TransientOptions(5, "symmetric").IdleSeconds == 5,
        "Transient dwell uses the reference symmetric and asymmetric profiles.");
    var rotation = new GpuRendererWorkload(new RendererFixture("opengl"), new RendererFixture("vulkan"), clock, TimeSpan.FromSeconds(1));
    var rotations = new List<WorkloadEvent>();
    var rotationConfig = new StressConfig(["gpu"], 5, 1, Gpu: new(Renderer: "rotate"));
    await rotation.RunAsync(new(Guid.NewGuid(), new("gpu", rotationConfig), clock.GetTimestamp() + 2 * clock.TimestampFrequency, TimeSpan.FromSeconds(2)),
        item => { rotations.Add(item); return ValueTask.CompletedTask; }, default);
    Check(rotations.Last() is { Outcome: "partial", Verified: 6, GpuRenderers: { } coverage } &&
          coverage.Any(item => item is { Renderer: "dx12", State: "skipped" }) &&
          coverage.Where(item => item.State == "passed").Select(item => item.Renderer).SequenceEqual(["opengl", "vulkan"]),
        "Rotation records available renderers, skips unsupported ones and preserves verified work.");
    int probes = 0;
    var sharedGpu = new GpuWorkload(directory, (_, _) =>
    {
        probes++;
        return Task.FromResult(new WorkloadCapability(true, DeviceName: "Test GPU"));
    });
    var sharedWorkloads = new Dictionary<string, IWorkload>
    {
        ["gpu"] = sharedGpu, ["power"] = new CombinedWorkload(cpu, sharedGpu, clock),
    };
    await using var sharedController = new RunController(store, sharedWorkloads, clock, mutexName);
    var caps = await sharedController.CapabilitiesAsync(default);
    Check(caps["gpu"].Available && caps["power"].Available && probes == 1, "One enumeration supplies all GPU-backed capabilities");
    var sharedPreview = await sharedController.PreviewAsync(new(["gpu", "power"], 5, 1, Gpu: new(Renderer: "vulkan")));
    Check(sharedPreview.Unavailable.Count == 0 && probes == 2, "A new preview probes once using fresh device state");
    Console.WriteLine("Stress controller checks passed, including GPU enumeration sharing.");
}
catch (Exception error)
{
    Console.Error.WriteLine(error);
    return 1;
}
finally
{
    if (Directory.Exists(directory)) Directory.Delete(directory, recursive: true);
}

return 0;

static void Check(bool condition, string message)
{
    if (!condition) throw new InvalidOperationException(message);
}

static async Task Reject(Func<Task> action, string code)
{
    try { await action(); }
    catch (StressException error) when (error.Code == code) { return; }
    throw new InvalidOperationException($"Expected {code}");
}

sealed class TestWorkload : IWorkload
{
    private readonly System.Threading.Channels.Channel<PhaseExecution> phases = System.Threading.Channels.Channel.CreateUnbounded<PhaseExecution>();
    private Func<WorkloadEvent, ValueTask>? publish;
    public WorkloadEvent Result { get; set; } = new("done", Verified: 12);
    public ValueTask<WorkloadCapability> ProbeAsync(PhaseRequest phase, CancellationToken token) => ValueTask.FromResult(new WorkloadCapability(true));
    public async Task RunAsync(PhaseExecution execution, Func<WorkloadEvent, ValueTask> emit, CancellationToken token)
    {
        publish = emit;
        await emit(new("device_ready"));
        await phases.Writer.WriteAsync(execution);
        try { await Task.Delay(Timeout.InfiniteTimeSpan, token); }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        await emit(Result);
    }
    public Task<PhaseExecution> WaitForPhaseAsync() => phases.Reader.ReadAsync().AsTask().WaitAsync(TimeSpan.FromSeconds(5));
    public ValueTask ReportAsync(WorkloadEvent evidence) => publish!(evidence);
}

sealed class TestClock : TimeProvider
{
    private long ticks;
    private readonly List<TestTimer> timers = [];
    public override long TimestampFrequency => TimeSpan.TicksPerSecond;
    public override long GetTimestamp() => Interlocked.Read(ref ticks);
    public override DateTimeOffset GetUtcNow() => DateTimeOffset.UnixEpoch.AddTicks(GetTimestamp());
    public override ITimer CreateTimer(TimerCallback callback, object? state, TimeSpan dueTime, TimeSpan period)
    {
        var timer = new TestTimer(this, callback, state);
        timer.Change(dueTime, period);
        lock (timers) timers.Add(timer);
        return timer;
    }
    public void Advance(TimeSpan increment)
    {
        Interlocked.Add(ref ticks, increment.Ticks);
        TestTimer[] active;
        lock (timers) active = timers.ToArray();
        foreach (var timer in active) timer.Tick();
    }
    private sealed class TestTimer(TestClock clock, TimerCallback callback, object? state) : ITimer
    {
        private long deadline = long.MaxValue;
        public bool Change(TimeSpan dueTime, TimeSpan period)
        {
            Interlocked.Exchange(ref deadline, dueTime == Timeout.InfiniteTimeSpan ? long.MaxValue : clock.GetTimestamp() + dueTime.Ticks);
            return true;
        }
        public void Tick()
        {
            long target = Interlocked.Read(ref deadline);
            if (clock.GetTimestamp() >= target && Interlocked.CompareExchange(ref deadline, long.MaxValue, target) == target) callback(state);
        }
        public void Dispose() => Interlocked.Exchange(ref deadline, long.MaxValue);
        public ValueTask DisposeAsync() { Dispose(); return ValueTask.CompletedTask; }
    }
}

sealed class RendererFixture(string renderer) : IWorkload
{
    public ValueTask<WorkloadCapability> ProbeAsync(PhaseRequest request, CancellationToken token) =>
        ValueTask.FromResult(new WorkloadCapability(request.Configuration.Gpu!.Renderer == renderer, "fixture_unavailable", DeviceName: "Fixture GPU"));
    public async Task RunAsync(PhaseExecution execution, Func<WorkloadEvent, ValueTask> emit, CancellationToken token)
    {
        await emit(new("device_ready", GpuGraphics: new(renderer, false, null)));
        await emit(new("done", Verified: 3));
    }
}