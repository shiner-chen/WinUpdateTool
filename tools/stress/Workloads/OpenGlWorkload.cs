using System.Diagnostics;
using System.Globalization;
using System.Text.Json;

namespace Adlink.Stress;

internal sealed class OpenGlWorkload : IGatedWorkload
{
    public async ValueTask<WorkloadCapability> ProbeAsync(PhaseRequest phase, CancellationToken cancellationToken)
    {
        if (!OperatingSystem.IsWindows()) return new(false, "gpu_opengl_platform_unavailable");
        var settings = phase.Configuration.Gpu ?? new();
        if (settings.Target != "all") return new(false, "gpu_opengl_target_unavailable");
        if (phase.OpenGlProbes.TryGetValue(settings.Target, out var cached)) return cached;
        var capability = await ProbeWorkerAsync(cancellationToken);
        phase.OpenGlProbes.Add(settings.Target, capability);
        return capability;
    }

    private static async Task<WorkloadCapability> ProbeWorkerAsync(CancellationToken cancellationToken)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        deadline.CancelAfter(TimeSpan.FromSeconds(3));
        Process? worker = null;
        try
        {
            worker = Start(["--probe"]);
            var output = worker.StandardOutput.ReadToEndAsync(deadline.Token);
            var errors = worker.StandardError.ReadToEndAsync(deadline.Token);
            await Task.WhenAll(output, errors, worker.WaitForExitAsync(deadline.Token));
            if (worker.ExitCode != 0) return new(false, "gpu_opengl_unavailable");
            foreach (var line in (await output).Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
            {
                using var document = JsonDocument.Parse(line);
                var data = document.RootElement;
                if (PhaseMetrics.Label(data, "event") == "device" && PhaseMetrics.Label(data, "name") is { } name)
                    return new(true, Version: "OpenGL shader", DeviceId: "opengl:default", DeviceName: name);
            }
            return new(false, "gpu_opengl_unavailable");
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested) { return new(false, "gpu_opengl_probe_timeout"); }
        catch (Exception error) when (error is IOException or JsonException or System.ComponentModel.Win32Exception)
        {
            Console.Error.WriteLine(error.Message);
            return new(false, "gpu_opengl_unavailable");
        }
        finally
        {
            if (worker is not null)
            {
                if (!worker.HasExited) worker.Kill(entireProcessTree: true);
                worker.Dispose();
            }
        }
    }

    public Task RunAsync(PhaseExecution execution, Func<WorkloadEvent, ValueTask> emit, CancellationToken token) =>
        RunCoreAsync(execution, emit, null, token);

    public Task RunGatedAsync(PhaseExecution execution, Func<WorkloadEvent, ValueTask> emit,
        Action<Func<bool, Task>> registerGate, CancellationToken token) => RunCoreAsync(execution, emit, registerGate, token);

    private static async Task RunCoreAsync(PhaseExecution execution, Func<WorkloadEvent, ValueTask> emit,
        Action<Func<bool, Task>>? registerGate, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        var remaining = TimeProvider.System.GetElapsedTime(TimeProvider.System.GetTimestamp(), execution.DeadlineTimestamp);
        int seconds = Math.Max(1, (int)Math.Ceiling(remaining.TotalSeconds));
        string duration = seconds.ToString(CultureInfo.InvariantCulture);
        using var worker = Start(registerGate is null ? [duration] : [duration, "--idle", "--overdraw"]);
        using var input = new WorkerInput(worker);
        using var finished = new CancellationTokenSource();
        var stderr = worker.StandardError.ReadToEndAsync();
        var stop = StopAsync(worker, input, token, finished.Token);
        var acknowledgements = System.Threading.Channels.Channel.CreateUnbounded<bool>();
        bool ready = false;
        bool errorReported = false;
        WorkloadEvent? done = null;
        try
        {
            while (await worker.StandardOutput.ReadLineAsync() is { } line)
            {
                using var document = JsonDocument.Parse(line);
                var message = document.RootElement;
                var kind = PhaseMetrics.Label(message, "event");
                if (kind == "device")
                {
                    if (PhaseMetrics.Label(message, "api") != "opengl") throw new InvalidDataException("Unexpected OpenGL worker renderer.");
                    ready = true;
                    registerGate?.Invoke(async active =>
                    {
                        await input.SendAsync(active ? "active 1" : "active 0");
                        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
                        timeout.CancelAfter(TimeSpan.FromSeconds(3));
                        try
                        {
                            while (await acknowledgements.Reader.ReadAsync(timeout.Token) != active) { }
                        }
                        catch (OperationCanceledException) when (!token.IsCancellationRequested)
                        { throw new IOException("OpenGL did not acknowledge the load transition."); }
                    });
                    await emit(new("device_ready", Message: line, DeviceId: "opengl:default", GpuGraphics: new("opengl", false, null),
                        Metrics: new(Resolution: PhaseMetrics.Label(message, "res"))));
                }
                else if (kind == "gate" && registerGate is not null)
                {
                    acknowledgements.Writer.TryWrite(message.GetProperty("active").GetBoolean());
                }
                else if (kind == "fatal")
                {
                    errorReported = true;
                    await emit(new("error", Message: PhaseMetrics.Label(message, "message") ?? line, Outcome: ready ? "failed" : null));
                }
                else if (GpuWorkload.ReadResult(line) is { } evidence)
                {
                    if (evidence.Type == "done") done = evidence;
                    else await emit(evidence);
                }
            }
            await worker.WaitForExitAsync();
            var diagnostics = await stderr;
            if (worker.ExitCode == 0 && ready && done is not null) await emit(done);
            if (!errorReported && worker.ExitCode != 0 && !token.IsCancellationRequested)
                await emit(new("error", Message: string.IsNullOrWhiteSpace(diagnostics) ? $"OpenGL worker exited with code {worker.ExitCode}." : diagnostics.Trim()));
        }
        finally
        {
            acknowledgements.Writer.TryComplete();
            await finished.CancelAsync();
            await stop;
            if (!worker.HasExited) worker.Kill(entireProcessTree: true);
            await worker.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(4));
        }
    }

    private static async Task StopAsync(Process worker, WorkerInput input, CancellationToken token, CancellationToken finished)
    {
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(token, finished);
        try { await Task.Delay(Timeout.InfiniteTimeSpan, linked.Token); }
        catch (OperationCanceledException) when (linked.IsCancellationRequested) { }
        if (!token.IsCancellationRequested || finished.IsCancellationRequested) return;
        try
        {
            await input.SendAsync("stop");
            await worker.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(4), finished);
        }
        catch (OperationCanceledException) when (finished.IsCancellationRequested) { }
        catch (Exception error) when (error is IOException or TimeoutException or InvalidOperationException)
        {
            if (!worker.HasExited) worker.Kill(entireProcessTree: true);
        }
    }

    private static Process Start(IReadOnlyList<string> args)
    {
        string executable = Environment.ProcessPath ?? throw new IOException("Cannot determine the OpenGL worker path.");
        var start = new ProcessStartInfo(executable)
        {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true,
            RedirectStandardOutput = true, RedirectStandardError = true,
        };
        if (Path.GetFileNameWithoutExtension(executable).Equals("dotnet", StringComparison.OrdinalIgnoreCase))
            start.ArgumentList.Add(Path.Combine(AppContext.BaseDirectory, "adlink-stress.dll"));
        start.ArgumentList.Add("opengl-worker");
        foreach (string arg in args) start.ArgumentList.Add(arg);
        return Process.Start(start) ?? throw new IOException("Cannot start the OpenGL worker.");
    }
}
