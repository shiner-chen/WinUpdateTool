namespace Adlink.Stress;

internal sealed class CombinedWorkload(IWorkload cpu, IWorkload gpu, TimeProvider clock) : IWorkload
{
    public async ValueTask<WorkloadCapability> ProbeAsync(PhaseRequest phase, CancellationToken token)
    {
        var cpuCapability = await cpu.ProbeAsync(phase with { Test = "fma" }, token);
        if (!cpuCapability.Available) return cpuCapability;
        var gpuCapability = await gpu.ProbeAsync(GpuRequest(phase), token);
        return gpuCapability.Available
            ? gpuCapability with { Version = $"CPU {cpuCapability.Version}; GPU {gpuCapability.Version}" }
            : gpuCapability;
    }

    private static PhaseRequest GpuRequest(PhaseRequest phase) => phase with { Test = "gpu", Configuration = phase.Configuration with
        { Gpu = (phase.Configuration.Gpu ?? new()) with { Renderer = "vulkan", RayTracing = false } } };

    public async Task RunAsync(PhaseExecution execution, Func<WorkloadEvent, ValueTask> emit, CancellationToken token)
    {
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(token);
        using var gate = new SemaphoreSlim(1);
        var latest = new WorkloadEvent?[2];
        var completion = new WorkloadEvent?[2];
        var errors = new long[2];
        var verified = new long[2];
        bool endedEarly = false;
        async ValueTask Record(int index, WorkloadEvent result)
        {
            await gate.WaitAsync();
            try
            {
                latest[index] = result;
                verified[index] = Math.Max(verified[index], result.Verified);
                errors[index] = Math.Max(errors[index], result.Type == "error" || result.Outcome == "failed"
                    ? Math.Max(1, result.Errors) : result.Errors);
                if (result.Type == "done") completion[index] = result;
                string name = index == 0 ? "CPU" : "GPU";
                await emit(result with { Type = result.Type == "done" ? "stats" : result.Type,
                    Verified = verified.Min(), Errors = errors.Sum(),
                    Metrics = (result.Metrics ?? new()) with { CpuChecks = verified[0], GpuChecks = verified[1] }, Message = result.Message is null ? null : $"{name}: {result.Message}" });
            }
            finally { gate.Release(); }
        }
        async Task RunSide(IWorkload workload, string test, int index)
        {
            try
            {
                await workload.RunAsync(execution with { Request = test == "gpu" ? GpuRequest(execution.Request) : execution.Request with { Test = test } }, result => Record(index, result), linked.Token);
            }
            catch (OperationCanceledException) when (linked.IsCancellationRequested) { }
            catch (Exception error) { await Record(index, new("error", Message: error.Message)); }
            if (!token.IsCancellationRequested && clock.GetTimestamp() < execution.DeadlineTimestamp)
            {
                await gate.WaitAsync();
                try { endedEarly = true; }
                finally { gate.Release(); }
                await linked.CancelAsync();
            }
        }
        await Task.WhenAll(RunSide(cpu, "fma", 0), RunSide(gpu, "gpu", 1));
        if (latest.Any(item => item is null)) return;
        bool partial = endedEarly || completion.Any(item => item is null || item.Outcome == "partial");
        await emit(new("done", verified.Min(), errors.Sum(), Message: partial ? "power_partial_coverage" : null,
            Outcome: partial ? "partial" : null));
    }
}
