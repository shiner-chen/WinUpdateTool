namespace Adlink.Stress;

internal sealed record GpuOptions(string Target = "all", string Renderer = "rotate", bool RayTracing = true,
    bool ErrorCheck = true, bool MaxThermal = true);
internal sealed record TransientOptions(int PeriodS = 2, string Duty = "symmetric")
{
    internal int IdleSeconds => PeriodS + (Duty == "asymmetric" ? 2 : 0);
}
internal sealed record StressConfig(string[] Tests, int DurationMin, int Cycles, bool StopOnFail = true,
    bool AutoExport = true, string DiskCapBytes = "200000000000", GpuOptions? Gpu = null, TransientOptions? Transient = null)
{
    internal static readonly string[] TestOrder = ["cpu", "cache", "ram", "gpu", "vram", "disk", "power", "transient"];

    internal StressConfig Validate()
    {
        GpuOptions gpu = Gpu ?? new();
        TransientOptions transient = Transient ?? new();
        if (Tests is null || Tests.Length == 0 || Tests.Length > TestOrder.Length ||
            Tests.Distinct(StringComparer.Ordinal).Count() != Tests.Length || Tests.Except(TestOrder, StringComparer.Ordinal).Any() ||
            DurationMin is not (5 or 15 or 60) || Cycles is < 1 or > 5 ||
            DiskCapBytes is not ("200000000000" or "500000000000" or "1000000000000") ||
            gpu.Renderer is not ("rotate" or "opengl" or "dx12" or "vulkan") ||
            string.IsNullOrWhiteSpace(gpu.Target) || gpu.Target.Length > 128 || gpu.Target.Any(char.IsControl) ||
            transient.PeriodS is not (2 or 5) || transient.Duty is not ("symmetric" or "asymmetric"))
            throw new StressException("invalid_config", "Invalid stress test configuration.");
        return this with { Tests = Tests.ToArray(), Gpu = gpu, Transient = transient };
    }
}

internal sealed record StressPlan(Guid PlanId, StressConfig Configuration, int EstimatedSeconds,
    IReadOnlyList<PhasePlan> Phases, IReadOnlyList<PhasePlan> Unavailable);
internal sealed record PhasePlan(Guid PhaseId, int Cycle, string Test, WorkloadCapability Capability);
internal sealed record PhaseResult(Guid PhaseId, int Cycle, string Test, string State, string? Reason = null,
    double ElapsedSeconds = 0, long Verified = 0, long Errors = 0, DateTimeOffset? StartedAt = null,
    DateTimeOffset? FinishedAt = null, string? EngineVersion = null, long BytesWritten = 0, long BytesVerified = 0,
    double? WriteBytesPerSecond = null, double? ReadBytesPerSecond = null, GpuGraphics? GpuGraphics = null,
    PhaseMetrics? Metrics = null, string? DeviceName = null, IReadOnlyList<GpuRendererResult>? GpuRenderers = null);
internal sealed record GpuRendererResult(string Renderer, string State, long Verified = 0, long Errors = 0, string? Reason = null);
internal sealed record GpuGraphics(string Renderer, bool? RayTracing, string? RayTracingNote);
internal sealed record StressRun(Guid RunId, string State, StressConfig Configuration, int EstimatedSeconds,
    IReadOnlyList<PhaseResult> Phases, Guid? CurrentPhaseId, DateTimeOffset StartedAt, DateTimeOffset? FinishedAt = null,
    double ElapsedSeconds = 0, string? Reason = null, int Version = 1, string? ReportError = null, HardwareEventResult? HardwareEvents = null,
    bool ReportExportDeferred = false);
internal sealed class StressException(string code, string message) : Exception(message)
{
    internal string Code { get; } = code;
}
