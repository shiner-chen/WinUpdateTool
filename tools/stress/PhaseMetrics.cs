using System.Text.Json;

namespace Adlink.Stress;

internal sealed record PhaseMetrics(long? Workers = null, string? Kernel = null, string? InstructionSet = null,
    double? Rate = null, long? Work = null, long? AllocatedBytes = null, long? Passes = null,
    string? Pattern = null, long? PatternIndex = null, long? PatternCount = null, string? MemoryStage = null,
    long? StoredErrors = null, long? ReadErrors = null, double? FramesPerSecond = null, long? Frames = null,
    long? RenderLayers = null, string? Resolution = null, string? ComputeMode = null,
    long? CpuChecks = null, long? GpuChecks = null, string? TransientState = null, long? TransientCycles = null, long? TransientOnSeconds = null, long? TransientOffSeconds = null)
{
    internal PhaseMetrics Update(PhaseMetrics? current) => current is null ? this : new(
        current.Workers ?? Workers, current.Kernel ?? Kernel, current.InstructionSet ?? InstructionSet,
        current.Rate ?? Rate, current.Work ?? Work, current.AllocatedBytes ?? AllocatedBytes, current.Passes ?? Passes,
        current.Pattern ?? Pattern, current.PatternIndex ?? PatternIndex, current.PatternCount ?? PatternCount, current.MemoryStage ?? MemoryStage,
        current.StoredErrors ?? StoredErrors, current.ReadErrors ?? ReadErrors, current.FramesPerSecond ?? FramesPerSecond, current.Frames ?? Frames,
        current.RenderLayers ?? RenderLayers, current.Resolution ?? Resolution, current.ComputeMode ?? ComputeMode,
        current.CpuChecks ?? CpuChecks, current.GpuChecks ?? GpuChecks,
        current.TransientState ?? TransientState, current.TransientCycles ?? TransientCycles,
        current.TransientOnSeconds ?? TransientOnSeconds, current.TransientOffSeconds ?? TransientOffSeconds);

    internal static long? Integer(JsonElement message, string name) =>
        message.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.Number && value.TryGetInt64(out long count) && count >= 0
            ? count : null;

    internal static double? Number(JsonElement message, string name) =>
        message.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.Number && value.TryGetDouble(out double number) &&
            double.IsFinite(number) && number >= 0 ? number : null;

    internal static string? Label(JsonElement message, string name) =>
        message.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
}
