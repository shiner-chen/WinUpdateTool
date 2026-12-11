namespace Adlink.Stress;

internal interface IWorkload
{
    ValueTask<WorkloadCapability> ProbeAsync(PhaseRequest phase, CancellationToken cancellationToken);
    Task RunAsync(PhaseExecution execution, Func<WorkloadEvent, ValueTask> emit, CancellationToken cancellationToken);
}

internal interface IGatedWorkload : IWorkload
{
    Task RunGatedAsync(PhaseExecution execution, Func<WorkloadEvent, ValueTask> emit,
        Action<Func<bool, Task>> registerGate, CancellationToken token);
}

internal sealed record WorkloadCapability(bool Available, string? Reason = null, string? Version = null, string? DeviceId = null, string? DeviceName = null);
internal sealed record PhaseRequest(string Test, StressConfig Configuration)
{
    // Copies created with `with` share device results within this preflight only.
    internal Dictionary<string, WorkloadCapability> VulkanProbes { get; } = new(StringComparer.Ordinal);
    internal Dictionary<string, WorkloadCapability> OpenGlProbes { get; } = new(StringComparer.Ordinal);
}
internal sealed record PhaseExecution(Guid PhaseId, PhaseRequest Request, long DeadlineTimestamp, TimeSpan Duration, long? WriteBudget = null);
internal sealed record WorkloadEvent(string Type, long Verified = 0, long Errors = 0, string? Message = null,
    string? DeviceId = null, string? Outcome = null, long BytesWritten = 0, long BytesVerified = 0,
    double? WriteBytesPerSecond = null, double? ReadBytesPerSecond = null, GpuGraphics? GpuGraphics = null, PhaseMetrics? Metrics = null, IReadOnlyList<GpuRendererResult>? GpuRenderers = null);
