namespace Adlink.Stress;

internal sealed class TransientWorkload(IGatedWorkload cpu, IGatedWorkload gpu, TimeProvider clock) : IWorkload
{
    public async ValueTask<WorkloadCapability> ProbeAsync(PhaseRequest phase, CancellationToken token)
    {
        var engine = await cpu.ProbeAsync(phase, token);
        if (!engine.Available) return engine;
        var graphics = await gpu.ProbeAsync(phase, token);
        return graphics.Available ? graphics with { Version = $"CPU {engine.Version} / {graphics.Version}" } : graphics;
    }

    public async Task RunAsync(PhaseExecution execution, Func<WorkloadEvent, ValueTask> emit, CancellationToken token)
    {
        var options = execution.Request.Configuration.Transient ?? new();
        using var sides = CancellationTokenSource.CreateLinkedTokenSource(token);
        using var publisher = new SemaphoreSlim(1);
        var cpuGate = new TaskCompletionSource<Func<bool, Task>>(TaskCreationOptions.RunContinuationsAsynchronously);
        var gpuGate = new TaskCompletionSource<Func<bool, Task>>(TaskCreationOptions.RunContinuationsAsynchronously);
        var checks = new long[2];
        var errors = new long[2];
        var completed = new bool[2];
        long cycles = 0;
        bool active = false;
        bool started = false;
        bool endedEarly = false;

        async ValueTask Publish(WorkloadEvent evidence, int? side = null)
        {
            await publisher.WaitAsync();
            try
            {
                if (side is int index)
                {
                    checks[index] = Math.Max(checks[index], evidence.Verified);
                    errors[index] = Math.Max(errors[index], evidence.Type == "error" || evidence.Outcome == "failed"
                        ? Math.Max(1, evidence.Errors) : evidence.Errors);
                    if (evidence.Type == "done") completed[index] = evidence.Outcome is null;
                }
                await emit(evidence with {
                    Type = side is not null && evidence.Type == "done" ? "stats" : evidence.Type,
                    Verified = Math.Min(checks[0], checks[1]), Errors = errors.Sum(),
                    Metrics = (evidence.Metrics ?? new()) with { CpuChecks = checks[0], GpuChecks = checks[1],
                        TransientState = started ? active ? "active" : "idle" : null, TransientCycles = cycles,
                        TransientOnSeconds = options.PeriodS, TransientOffSeconds = options.IdleSeconds },
                });
            }
            finally { publisher.Release(); }
        }

        async Task RunSideAsync(IGatedWorkload backend, int index, TaskCompletionSource<Func<bool, Task>> ready)
        {
            try
            {
                await backend.RunGatedAsync(execution, evidence => Publish(evidence, index), gate => ready.TrySetResult(gate), sides.Token);
            }
            catch (OperationCanceledException) when (sides.IsCancellationRequested) { }
            catch (Exception error) { await Publish(new("error", Message: error.Message), index); }
            if (!token.IsCancellationRequested && clock.GetTimestamp() < execution.DeadlineTimestamp)
            {
                endedEarly = true;
                await sides.CancelAsync();
            }
        }

        var cpuTask = RunSideAsync(cpu, 0, cpuGate);
        var gpuTask = RunSideAsync(gpu, 1, gpuGate);
        try
        {
            var gates = await Task.WhenAll(cpuGate.Task, gpuGate.Task).WaitAsync(sides.Token);
            long next = clock.GetTimestamp();
            bool nextActive = true;
            while (!sides.IsCancellationRequested && next < execution.DeadlineTimestamp)
            {
                var delay = clock.GetElapsedTime(clock.GetTimestamp(), next);
                if (delay > TimeSpan.Zero) await Task.Delay(delay, clock, sides.Token);
                sides.Token.ThrowIfCancellationRequested();
                await Task.WhenAll(gates.Select(gate => gate(nextActive)));
                await publisher.WaitAsync(sides.Token);
                try
                {
                    if (nextActive && started) cycles++;
                    active = nextActive;
                    started = true;
                    next = clock.GetTimestamp() + (active ? options.PeriodS : options.IdleSeconds) * clock.TimestampFrequency;
                    await emit(new("load_changed", Math.Min(checks[0], checks[1]), errors.Sum(), Message: active ? "transient_active" : "transient_idle",
                        Metrics: new(CpuChecks: checks[0], GpuChecks: checks[1], TransientState: active ? "active" : "idle", TransientCycles: cycles,
                            TransientOnSeconds: options.PeriodS, TransientOffSeconds: options.IdleSeconds)));
                }
                finally { publisher.Release(); }
                nextActive = !nextActive;
            }
        }
        catch (OperationCanceledException) when (sides.IsCancellationRequested) { }
        catch (Exception error) { await Publish(new("error", Message: error.Message), 0); await sides.CancelAsync(); }
        finally { await Task.WhenAll(cpuTask, gpuTask); }

        bool partial = endedEarly || cycles == 0 || completed.Any(result => !result);
        await Publish(new("done", Message: partial ? "transient_partial_coverage" : null, Outcome: partial ? "partial" : null));
    }
}
