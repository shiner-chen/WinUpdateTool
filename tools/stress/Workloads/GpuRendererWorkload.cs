namespace Adlink.Stress;

internal sealed class GpuRendererWorkload(IWorkload openGl, IWorkload native, TimeProvider clock, TimeSpan segmentLength) : IWorkload
{
    private static readonly string[] Rotation = ["opengl", "dx12", "vulkan"];

    public async ValueTask<WorkloadCapability> ProbeAsync(PhaseRequest phase, CancellationToken token)
    {
        string renderer = (phase.Configuration.Gpu ?? new()).Renderer;
        if (renderer != "rotate") return await Backend(renderer).ProbeAsync(phase, token);
        var candidates = await PreflightAsync(phase, token);
        return candidates.FirstOrDefault(entry => entry.Capability.Available)?.Capability
            ?? new(false, "gpu_renderers_unavailable");
    }

    public async Task RunAsync(PhaseExecution execution, Func<WorkloadEvent, ValueTask> emit, CancellationToken token)
    {
        string mode = (execution.Request.Configuration.Gpu ?? new()).Renderer;
        if (mode != "rotate")
        {
            await Backend(mode).RunAsync(execution, emit, token);
            return;
        }
        var entries = await PreflightAsync(execution.Request, token);
        var remaining = execution.Duration;
        bool failed = false;
        while (!token.IsCancellationRequested && remaining > TimeSpan.Zero)
        {
            if (clock.GetTimestamp() >= execution.DeadlineTimestamp || !entries.Any(entry => entry.CanRun)) break;
            foreach (var entry in entries)
            {
                var timeLeft = clock.GetElapsedTime(clock.GetTimestamp(), execution.DeadlineTimestamp);
                if (token.IsCancellationRequested || timeLeft <= TimeSpan.Zero || remaining <= TimeSpan.Zero) break;
                if (!entry.CanRun) continue;
                var duration = Min(segmentLength, Min(remaining, timeLeft));
                var deadline = Math.Min(execution.DeadlineTimestamp, clock.GetTimestamp() + (long)(duration.TotalSeconds * clock.TimestampFrequency));
                var segment = execution with { Request = ForRenderer(execution.Request, entry.RendererId), Duration = duration, DeadlineTimestamp = deadline };
                long checks = 0, errors = 0;
                bool ready = false;
                WorkloadEvent? done = null;
                string? fault = null;
                string previous = entry.State;
                entry.State = previous == "failed" ? previous : "running";
                if (entry.State == "running") entry.Reason = null;
                await emit(Totals(new("renderer_changed", Message: entry.RendererId), entries));
                try
                {
                    await Backend(entry.RendererId).RunAsync(segment, async evidence =>
                    {
                        if (evidence.Type == "device_ready") ready = true;
                        if (evidence.Type == "done") done = evidence;
                        checks = Math.Max(checks, evidence.Verified);
                        bool verifiedError = evidence.Outcome == "failed" || evidence.Type == "error" && ready;
                        errors = Math.Max(errors, verifiedError ? Math.Max(1, evidence.Errors) : evidence.Errors);
                        if (evidence.Type == "error") fault = evidence.Message;
                        // A backend that cannot initialize can be skipped. A device loss is evidence of failure.
                        if (ready || evidence.Type != "error" || verifiedError)
                            await emit(Totals(evidence with { Type = evidence.Type == "done" ? "stats" : evidence.Type }, entries, checks, errors));
                    }, token);
                }
                catch (OperationCanceledException) when (token.IsCancellationRequested) { }
                catch (Exception error) { fault = error.Message; }

                entry.Verified += checks;
                if (!ready && checks == 0 && fault is not null && !token.IsCancellationRequested && errors == 0)
                {
                    entry.Disabled = true;
                    entry.State = previous switch { "failed" => "failed", "passed" => "partial", _ => "skipped" };
                    entry.Reason = fault;
                }
                else if (errors > 0 || (ready && fault is not null))
                {
                    entry.Errors += Math.Max(1, errors);
                    entry.State = "failed";
                    entry.Disabled = true;
                    entry.Reason = fault;
                    failed = true;
                }
                else if (previous != "failed")
                {
                    entry.State = ready && checks > 0 && done is { Outcome: null } ? "passed" : "partial";
                    entry.Reason = entry.State == "partial" ? "gpu_renderer_incomplete" : null;
                }
                await emit(Totals(new(failed && execution.Request.Configuration.StopOnFail ? "error" : "renderer_result", Message: fault ?? entry.RendererId), entries));
                if (failed && execution.Request.Configuration.StopOnFail) return;
                if (!entry.Disabled) remaining -= duration;
            }
        }
        bool partial = entries.Any(entry => entry.State != "passed");
        await emit(Totals(new("done", Message: partial ? "gpu_renderer_partial_coverage" : null,
            Outcome: partial ? "partial" : null), entries));
    }

    private async Task<Renderer[]> PreflightAsync(PhaseRequest phase, CancellationToken token)
    {
        var entries = new List<Renderer>(Rotation.Length);
        foreach (string renderer in Rotation)
            entries.Add(new(renderer, await Backend(renderer).ProbeAsync(ForRenderer(phase, renderer), token)));
        var selectedGpu = entries.FirstOrDefault(entry => entry.RendererId == "vulkan" && entry.Capability.Available)?.Capability;
        if (selectedGpu?.DeviceName is { } expected && entries[0].Capability.DeviceName is { } actual &&
            !string.Equals(expected, actual, StringComparison.OrdinalIgnoreCase))
            entries[0] = new("opengl", new(false, "gpu_opengl_device_mismatch", DeviceName: actual));
        return entries.ToArray();
    }

    private IWorkload Backend(string renderer) => renderer == "opengl" ? openGl : native;
    private static PhaseRequest ForRenderer(PhaseRequest request, string renderer) => request with
    {
        Configuration = request.Configuration with { Gpu = (request.Configuration.Gpu ?? new()) with { Renderer = renderer } },
    };
    private static WorkloadEvent Totals(WorkloadEvent evidence, IEnumerable<Renderer> entries, long checks = 0, long errors = 0) => evidence with
    {
        Verified = entries.Sum(entry => entry.Verified) + checks,
        Errors = entries.Sum(entry => entry.Errors) + errors,
        GpuRenderers = entries.Select(entry => new GpuRendererResult(entry.RendererId, entry.State, entry.Verified, entry.Errors, entry.Reason)).ToArray(),
    };
    private static TimeSpan Min(TimeSpan first, TimeSpan second) => first <= second ? first : second;

    private sealed class Renderer(string renderer, WorkloadCapability capability)
    {
        internal string RendererId { get; } = renderer;
        internal WorkloadCapability Capability { get; } = capability;
        internal bool Disabled { get; set; }
        internal bool CanRun => Capability.Available && !Disabled;
        internal string State { get; set; } = capability.Available ? "partial" : "skipped";
        internal string? Reason { get; set; } = capability.Available ? "not_run" : capability.Reason;
        internal long Verified { get; set; }
        internal long Errors { get; set; }
    }
}
