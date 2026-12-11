using System.Text.Json;

namespace Adlink.Stress;

internal sealed record RunDetails(Guid RunId, IReadOnlyList<RunEvent> Events,
    IReadOnlyList<RunSeries> Series, long BucketMs);
internal sealed record RunEvent(Guid PhaseId, DateTimeOffset At, WorkloadEvent Evidence);
internal sealed record RunSample(long SampledAtMs, double? Value, string Unit, string Source, string Status);
internal sealed record RunSeries(string MetricId, string DeviceId, IReadOnlyList<RunSample> Samples, double? Peak, double? Average);
internal sealed record RunTelemetry(Guid PhaseId, DateTimeOffset At, TelemetryObservation Sample);

internal static class RunDetailReader
{
    internal static RunDetails Read(string directory, StressRun run)
    {
        var phases = run.Phases.Select(phase => phase.PhaseId).ToHashSet();
        long start = run.StartedAt.ToUnixTimeMilliseconds();
        long elapsedMs = run.FinishedAt is { } finished ? finished.ToUnixTimeMilliseconds() - start : (long)(run.ElapsedSeconds * 1000);
        long bucketMs = Math.Max(1, (elapsedMs + 199) / 200);
        var events = Lines<RunEvent>(Path.Combine(directory, $"{run.RunId:D}.ndjson"))
            .Where(item => phases.Contains(item.PhaseId) && item.Evidence.Type != "stats")
            .TakeLast(100).ToArray();
        var series = new Dictionary<(string Metric, string Device), SeriesBuilder>();
        foreach (var entry in Lines<RunTelemetry>(Path.Combine(directory, $"{run.RunId:D}.telemetry.ndjson")))
        {
            if (!phases.Contains(entry.PhaseId)) continue;
            long stamp = entry.At.ToUnixTimeMilliseconds();
            if (stamp < start || stamp > start + elapsedMs) continue;
            if (entry.Sample.Reason is not null)
            {
                foreach (var builder in series.Values) builder.Add(new(stamp, null, "", "", "unavailable"));
                continue;
            }
            foreach (var item in entry.Sample.Readings)
            {
                if (item.ValueKind != JsonValueKind.Object) continue;
                string? metric = PhaseMetrics.Label(item, "metric_id"), device = PhaseMetrics.Label(item, "device_id");
                if (metric is null || device is null) continue;
                if (!series.TryGetValue((metric, device), out var builder))
                {
                    builder = new(start, bucketMs, Math.Max(start, start + elapsedMs - 30_000));
                    series.Add((metric, device), builder);
                }
                string status = PhaseMetrics.Label(item, "status") ?? "unavailable";
                double? value = status == "read" && item.TryGetProperty("value", out var raw) &&
                    raw.ValueKind == JsonValueKind.Number && raw.TryGetDouble(out double number) && double.IsFinite(number) ? number : null;
                builder.Add(new(stamp, value, PhaseMetrics.Label(item, "unit") ?? "",
                    PhaseMetrics.Label(item, "source") ?? "", value.HasValue ? "read" : "unavailable"));
            }
        }
        return new(run.RunId, events, series.Select(pair => pair.Value.Build(pair.Key.Metric, pair.Key.Device)).ToArray(), bucketMs);
    }

    private static IEnumerable<T> Lines<T>(string path) where T : class
    {
        FileStream stream;
        try { stream = new(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete); }
        catch (FileNotFoundException) { yield break; }
        catch (DirectoryNotFoundException) { yield break; }
        using var reader = new StreamReader(stream);
        while (reader.ReadLine() is { } line)
        {
            T? item;
            try { item = JsonSerializer.Deserialize<T>(line, Protocol.Json); }
            catch (JsonException) { continue; }
            if (item is not null) yield return item;
        }
    }

    private sealed class SeriesBuilder(long start, long width, long recentStart)
    {
        private readonly List<RunSample> result = [];
        private long bucket = -1, count;
        private double sum;
        private double? peak;
        private RunSample? first, last, minimum, maximum, missing;

        internal void Add(RunSample sample)
        {
            long next = sample.SampledAtMs >= recentStart ? sample.SampledAtMs - start : (sample.SampledAtMs - start) / width;
            if (next != bucket)
            {
                Flush();
                bucket = next;
                first = last = minimum = maximum = missing = null;
            }
            first ??= sample;
            last = sample;
            if (sample.Value is not { } value) { missing ??= sample; return; }
            if (minimum?.Value is not { } low || value < low) minimum = sample;
            if (maximum?.Value is not { } high || value > high) maximum = sample;
            peak = Math.Max(peak ?? value, value);
            sum += value;
            count++;
        }

        internal RunSeries Build(string metric, string device)
        {
            Flush();
            return new(metric, device, result, peak, count == 0 ? null : sum / count);
        }

        private void Flush()
        {
            result.AddRange(new[] { first, minimum, maximum, missing, last }.OfType<RunSample>()
                .Distinct().OrderBy(item => item.SampledAtMs));
        }
    }
}
