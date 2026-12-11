using System.Diagnostics;
using System.Globalization;
using System.Text.Json;

namespace Adlink.Stress;

internal sealed class GpuWorkload(string toolsRoot, Func<PhaseRequest, CancellationToken, Task<WorkloadCapability>>? probe = null) : IWorkload
{
    private const string Id = "gpu-power-helper";
    private const string EntryPoint = "stresslab/win-x64/gpu_power_helper.exe";

    public async ValueTask<WorkloadCapability> ProbeAsync(PhaseRequest phase, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        var settings = phase.Configuration.Gpu ?? new();
        if (settings.Renderer is not ("vulkan" or "dx12")) return new(false, "gpu_renderer_unverified");
        if (!settings.ErrorCheck) return new(false, "gpu_calibration_mode_unavailable");
        if (phase.VulkanProbes.TryGetValue(settings.Target, out var capability)) return capability;
        capability = probe is null ? (await SelectAsync(phase, cancellationToken)).Capability : await probe(phase, cancellationToken);
        phase.VulkanProbes.Add(settings.Target, capability);
        return capability;
    }

    private async Task<(WorkloadCapability Capability, string? Path, Device? Device)> SelectAsync(PhaseRequest phase, CancellationToken token)
    {
        var plugin = StressPlugin.Locate(toolsRoot, Id, EntryPoint, "gpu_helper");
        if (plugin.Path is null) return (plugin.Capability, null, null);
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
            timeout.CancelAfter(TimeSpan.FromSeconds(4));
            using var child = Spawn(plugin.Path, ["--list"]);
            string inventory;
            try
            {
                var output = child.StandardOutput.ReadToEndAsync(timeout.Token);
                var diagnostics = child.StandardError.BaseStream.CopyToAsync(Stream.Null, timeout.Token);
                await Task.WhenAll(child.WaitForExitAsync(timeout.Token), output, diagnostics);
                if (child.ExitCode != 0) return Unavailable("gpu_probe_failed");
                inventory = await output;
            }
            finally { if (!child.HasExited) child.Kill(entireProcessTree: true); }

            var devices = ReadDevices(inventory);
            if (devices.Count == 0) return Unavailable("gpu_no_compatible_device");
            if (devices.Count != 1) return Unavailable("gpu_multiple_devices_unverified");
            var device = devices[0];
            var settings = phase.Configuration.Gpu ?? new();
            if (settings.Target != "all" && settings.Target != DeviceId(device)) return Unavailable("gpu_target_unavailable");
            if (settings.Renderer is not ("vulkan" or "dx12")) return Unavailable("gpu_renderer_unverified");
            if (!settings.ErrorCheck) return Unavailable("gpu_calibration_mode_unavailable");
            return (plugin.Capability with { DeviceId = DeviceId(device), DeviceName = device.Name }, plugin.Path, device);
        }
        catch (OperationCanceledException) when (!token.IsCancellationRequested) { return Unavailable("gpu_probe_timeout"); }
        catch (Exception error) when (error is JsonException or IOException or System.ComponentModel.Win32Exception or InvalidOperationException or KeyNotFoundException)
        {
            Console.Error.WriteLine(error.Message);
            return Unavailable("gpu_probe_failed");
        }
    }

    public async Task RunAsync(PhaseExecution execution, Func<WorkloadEvent, ValueTask> emit, CancellationToken cancellationToken)
    {
        var selected = await SelectAsync(execution.Request, cancellationToken);
        if (selected.Path is null || selected.Device is not { } device) throw new InvalidOperationException(selected.Capability.Reason);
        var settings = execution.Request.Configuration.Gpu ?? new();
        TimeSpan remaining = TimeProvider.System.GetElapsedTime(TimeProvider.System.GetTimestamp(), execution.DeadlineTimestamp);
        int seconds = Math.Max(1, (int)Math.Ceiling(remaining.TotalSeconds));
        cancellationToken.ThrowIfCancellationRequested();
        using var child = Spawn(selected.Path, Arguments(settings, device.Index, seconds));
        using var forced = new CancellationTokenSource();
        using var registration = cancellationToken.Register(() =>
        {
            TimeSpan sinceDeadline = TimeProvider.System.GetElapsedTime(execution.DeadlineTimestamp);
            forced.CancelAfter(sinceDeadline >= TimeSpan.Zero ? TimeSpan.FromSeconds(4) : TimeSpan.Zero);
        });
        var diagnostics = child.StandardError.BaseStream.CopyToAsync(Stream.Null, forced.Token);
        try
        {
            await ReadRunAsync(child, device, settings.Renderer, emit, forced.Token);
            await child.WaitForExitAsync(forced.Token);
            await diagnostics;
            if (child.ExitCode != 0) await emit(new("error", Message: $"GPU helper exited with code {child.ExitCode}."));
        }
        catch (OperationCanceledException) when (forced.IsCancellationRequested) { }
        finally
        {
            if (!child.HasExited) child.Kill(entireProcessTree: true);
            await child.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(4));
        }
    }

    private static async Task ReadRunAsync(Process child, Device device, string renderer, Func<WorkloadEvent, ValueTask> emit, CancellationToken token)
    {
        bool ready = false;
        WorkloadEvent? result = null;
        while (await child.StandardOutput.ReadLineAsync(token) is { } line)
        {
            using var document = JsonDocument.Parse(line);
            var message = document.RootElement;
            if (message.GetProperty("event").GetString() == "device")
            {
                var actual = ReadDevice(message, device, renderer);
                ready = true;
                await emit(actual);
            }
            var evidence = ReadResult(message);
            if (evidence?.Type == "done") result = evidence;
            else if (evidence is not null)
            {
                if (!ready && message.GetProperty("event").GetString() == "fatal") evidence = evidence with { Outcome = null };
                await emit(evidence);
            }
        }
        await child.WaitForExitAsync(token);
        if (result is not null && ready && child.ExitCode == 0) await emit(result);
    }

    internal static string[] Arguments(GpuOptions settings, int index, int seconds) =>
        ["--mode", "game", "--api", settings.Renderer, "--rt", settings.RayTracing ? "auto" : "off",
            "--device", index.ToString(CultureInfo.InvariantCulture), "--duration", seconds.ToString(CultureInfo.InvariantCulture)];

    internal static WorkloadEvent ReadDevice(string line, Device device, string renderer)
    {
        using var document = JsonDocument.Parse(line);
        return ReadDevice(document.RootElement, device, renderer);
    }

    private static WorkloadEvent ReadDevice(JsonElement message, Device device, string renderer)
    {
        if (message.GetProperty("name").GetString() != device.Name || message.GetProperty("api").GetString() != renderer)
            throw new InvalidDataException("GPU helper started on an unexpected device or renderer.");
        bool? rayTracing = message.TryGetProperty("rt", out var rt) && rt.ValueKind is JsonValueKind.True or JsonValueKind.False
            ? rt.GetBoolean() : null;
        string? note = message.TryGetProperty("rt_note", out var detail) && detail.ValueKind == JsonValueKind.String ? detail.GetString() : null;
        return new("device_ready", DeviceId: DeviceId(device), Message: message.GetRawText(),
            GpuGraphics: new(renderer, rayTracing, note), Metrics: new(Resolution: PhaseMetrics.Label(message, "res")));
    }

    internal static IReadOnlyList<Device> ReadDevices(string inventory)
    {
        var devices = new List<Device>();
        foreach (var line in inventory.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            using var document = JsonDocument.Parse(line);
            var item = document.RootElement;
            if (item.GetProperty("event").GetString() != "gpu") continue;
            int index = item.GetProperty("index").GetInt32();
            string? name = item.GetProperty("name").GetString();
            if (index < 0 || string.IsNullOrWhiteSpace(name) || devices.Any(device => device.Index == index))
                throw new InvalidDataException("Invalid GPU inventory.");
            devices.Add(new(index, name));
        }
        return devices;
    }

    internal static WorkloadEvent? ReadResult(string line)
    {
        using var document = JsonDocument.Parse(line);
        return ReadResult(document.RootElement);
    }

    private static WorkloadEvent? ReadResult(JsonElement message) => message.GetProperty("event").GetString() switch
    {
        "device_lost" or "fatal" => new("error", Message: message.GetRawText(), Outcome: "failed"),
        "status" => new("stats", Count(message, "checks"), Count(message, "errors"), Metrics: new(
            FramesPerSecond: PhaseMetrics.Number(message, "fps"), RenderLayers: PhaseMetrics.Integer(message, "layers"),
            ComputeMode: PhaseMetrics.Label(message, "compute"))),
        "done" => new("done", Count(message, "checks"), Count(message, "errors"),
            Metrics: new(Frames: PhaseMetrics.Integer(message, "frames"))),
        _ => null,
    };

    private static long Count(JsonElement message, string key) =>
        message.TryGetProperty(key, out var value) && value.TryGetInt64(out var count) && count >= 0
            ? count : throw new InvalidDataException($"Missing {key} count from GPU helper.");

    private static Process Spawn(string executable, string[] arguments)
    {
        var start = new ProcessStartInfo(executable) { UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardOutput = true, RedirectStandardError = true, WorkingDirectory = Path.GetDirectoryName(executable)! };
        foreach (var argument in arguments) start.ArgumentList.Add(argument);
        return Process.Start(start) ?? throw new IOException("The GPU helper could not start.");
    }

    private static string DeviceId(Device device) => $"vulkan:{device.Index}";
    private static (WorkloadCapability, string?, Device?) Unavailable(string reason) => (new(false, reason), null, null);
    internal sealed record Device(int Index, string Name);
}
