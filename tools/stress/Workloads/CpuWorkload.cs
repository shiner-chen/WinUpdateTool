using System.Diagnostics;
using System.Text.Json;

namespace Adlink.Stress;

internal sealed class CpuWorkload(string toolsRoot) : IGatedWorkload
{
    public ValueTask<WorkloadCapability> ProbeAsync(PhaseRequest phase, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (phase.Test == "fma" && !System.Runtime.Intrinsics.X86.Fma.IsSupported)
            return ValueTask.FromResult(new WorkloadCapability(false, "cpu_fma_unavailable"));
        return ValueTask.FromResult(Locate().Capability);
    }

    public Task RunAsync(PhaseExecution execution, Func<WorkloadEvent, ValueTask> emit, CancellationToken cancellationToken) =>
        RunCoreAsync(execution, emit, null, cancellationToken);

    public Task RunGatedAsync(PhaseExecution execution, Func<WorkloadEvent, ValueTask> emit,
        Action<Func<bool, Task>> registerGate, CancellationToken token) => RunCoreAsync(execution, emit, registerGate, token);

    private async Task RunCoreAsync(PhaseExecution execution, Func<WorkloadEvent, ValueTask> emit,
        Action<Func<bool, Task>>? registerGate, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        var plugin = Locate();
        if (plugin.Path is null) throw new InvalidOperationException(plugin.Capability.Reason);
        var start = new ProcessStartInfo(plugin.Path)
        {
            WorkingDirectory = Path.GetDirectoryName(plugin.Path)!, UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardOutput = true, RedirectStandardError = true, RedirectStandardInput = true,
        };
        var test = execution.Request.Test;
        var args = test switch
        {
            "cpu" => new[] { "cpu", "--workload", "mixed" },
            "transient" => new[] { "cpu", "--workload", "mixed", "--gate", Math.Max(1, Environment.ProcessorCount - 4).ToString(System.Globalization.CultureInfo.InvariantCulture) },
            "cache" => new[] { "cpu", "--workload", "cache" },
            "fma" => new[] { "cpu", "--workload", "power" },
            "ram" => new[] { "mem", "--percent", "75" },
            _ => throw new InvalidOperationException("Unsupported engine workload."),
        };
        foreach (var arg in args.Concat(["--duration", ((int)execution.Duration.TotalSeconds).ToString(System.Globalization.CultureInfo.InvariantCulture),
                     "--format", "json", "--stdin-control"])) start.ArgumentList.Add(arg);
        if (execution.Request.Configuration.StopOnFail) start.ArgumentList.Add("--stop-on-error");
        using var child = Process.Start(start) ?? throw new IOException("The CPU engine could not start.");
        using var readers = new CancellationTokenSource();
        using var input = new WorkerInput(child);
        var output = ReadEventsAsync(child, async result =>
        {
            if (registerGate is not null && result.Type == "device_ready")
            {
                await input.SendAsync("active 0");
                registerGate(active => input.SendAsync(active ? "active 1" : "active 0"));
            }
            await emit(result);
        }, readers.Token);
        var diagnostics = child.StandardError.BaseStream.CopyToAsync(Stream.Null, readers.Token);
        using var finished = new CancellationTokenSource();
        var stop = StopOnCancellationAsync(child, input, cancellationToken, finished.Token);
        try
        {
            var exited = child.WaitForExitAsync();
            if (await Task.WhenAny(exited, output) == output) await output;
            await exited;
            await Task.WhenAll(output, diagnostics).WaitAsync(TimeSpan.FromSeconds(4));
            if (child.ExitCode != 0) await emit(new("error", Message: $"CPU engine exited with code {child.ExitCode}."));
        }
        finally
        {
            await finished.CancelAsync();
            try { if (!child.HasExited) child.Kill(entireProcessTree: true); }
            finally { await readers.CancelAsync(); await stop; }
        }
    }

    private static async Task StopOnCancellationAsync(Process child, WorkerInput input, CancellationToken request, CancellationToken finished)
    {
        using var wait = CancellationTokenSource.CreateLinkedTokenSource(request, finished);
        try { await Task.Delay(Timeout.InfiniteTimeSpan, wait.Token); }
        catch (OperationCanceledException) when (wait.IsCancellationRequested) { }
        if (finished.IsCancellationRequested || child.HasExited) return;
        try
        {
            await input.SendAsync("stop");
            await child.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(4), finished);
        }
        catch (OperationCanceledException) when (finished.IsCancellationRequested) { }
        catch (Exception error) when (error is IOException or TimeoutException or InvalidOperationException)
        {
            if (!child.HasExited) child.Kill(entireProcessTree: true);
        }
    }

    private static async Task ReadEventsAsync(Process child, Func<WorkloadEvent, ValueTask> emit, CancellationToken token)
    {
        long verified = 0;
        long errors = 0;
        WorkloadEvent? terminal = null;
        while (await child.StandardOutput.ReadLineAsync(token) is { } line)
        {
            using var document = JsonDocument.Parse(line);
            var item = document.RootElement;
            var type = item.GetProperty("type").GetString();
            switch (type)
            {
                case "start":
                    await emit(new("device_ready", Metrics: new(Workers: PhaseMetrics.Integer(item, "workers"),
                        Kernel: PhaseMetrics.Label(item, "workload"), InstructionSet: PhaseMetrics.Label(item, "isa"),
                        AllocatedBytes: PhaseMetrics.Integer(item, "bytes"), PatternCount: PhaseMetrics.Integer(item, "patterns"))));
                    break;
                case "cpu_stats":
                    verified = item.GetProperty("blocks").EnumerateArray().Sum(count => count.GetInt64());
                    errors = item.GetProperty("errors_total").GetInt64();
                    await emit(new("stats", verified, errors, Metrics: new(Rate: PhaseMetrics.Number(item, "rate_total"),
                        Work: item.GetProperty("ops").EnumerateArray().Sum(count => count.GetInt64()))));
                    break;
                case "mem_phase":
                    await emit(new("stats", verified, errors, Metrics: new(MemoryStage: PhaseMetrics.Label(item, "phase"))));
                    break;
                case "mem_pattern":
                    await emit(new("stats", verified, errors, Metrics: new(Pattern: PhaseMetrics.Label(item, "name"),
                        PatternIndex: PhaseMetrics.Integer(item, "index"), PatternCount: PhaseMetrics.Integer(item, "count"),
                        MemoryStage: "verifying")));
                    break;
                case "mem_pass":
                    await emit(new("stats", verified, errors, Metrics: new(Passes: PhaseMetrics.Integer(item, "pass"))));
                    break;
                case "mem_stats":
                    verified = item.GetProperty("bytes").GetInt64();
                    errors = item.GetProperty("errors").GetInt64();
                    await emit(new("stats", verified, errors, BytesVerified: verified, Metrics: new(
                        Rate: PhaseMetrics.Number(item, "gbps") * 1e9, Passes: PhaseMetrics.Integer(item, "pass"),
                        Pattern: PhaseMetrics.Label(item, "name"), PatternIndex: PhaseMetrics.Integer(item, "index"),
                        StoredErrors: PhaseMetrics.Integer(item, "persistent"), ReadErrors: PhaseMetrics.Integer(item, "transient"))));
                    break;
                case "cpu_error":
                case "mem_error":
                    await emit(new("error", verified, Math.Max(1, errors), line));
                    break;
                case "done":
                    var result = item.GetProperty("result").GetString();
                    var reason = item.GetProperty("reason").GetString();
                    terminal = new("done", verified, item.GetProperty("errors").GetInt64(), reason,
                        Outcome: result == "pass" ? null : "failed",
                        Metrics: new(Passes: PhaseMetrics.Integer(item, "passes"), AllocatedBytes: PhaseMetrics.Integer(item, "bytes_tested")));
                    break;
            }
        }
        await child.WaitForExitAsync(token);
        if (terminal is not null && (child.ExitCode == 0 || terminal.Outcome == "failed")) await emit(terminal);
    }

    private (string? Path, WorkloadCapability Capability) Locate() =>
        StressPlugin.Locate(toolsRoot, "stresslab-engine", "stresslab/win-x64/stresslab-engine.exe", "engine");
}
