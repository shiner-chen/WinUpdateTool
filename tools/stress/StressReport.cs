using System.Globalization;
using System.Net;
using System.Text.Json;

namespace Adlink.Stress;

internal static class StressReport
{
    internal static void Export(StressRun run, string directory)
    {
        foreach (string format in new[] { "html", "txt", "json" })
            Save(run.RunId, format, Render(run, format), directory);
    }

    internal static string Save(Guid runId, string format, string content, string directory)
    {
        Directory.CreateDirectory(directory);
        string target = Path.GetFullPath(Path.Combine(directory, $"stress-{runId:D}.{format}"));
        string temporary = $"{target}.{Guid.NewGuid():N}.tmp";
        try
        {
            File.WriteAllText(temporary, content, System.Text.Encoding.UTF8);
            File.Move(temporary, target, overwrite: true);
            return target;
        }
        finally { File.Delete(temporary); }
    }

    internal static string Render(StressRun run, string format)
    {
        if (format == "json") return JsonSerializer.Serialize(run, new JsonSerializerOptions(Protocol.Json) { WriteIndented = true });
        string[] headings = ["Cycle", "Test", "State", "Seconds", "Checks", "Errors", "Written bytes", "Verified bytes", "Write MB/s", "Read MB/s", "Engine", "Renderer", "Ray tracing", "Ray tracing note", "Renderer coverage", "Transient cycles", "Load / idle seconds", "CPU checks", "GPU checks", "Reason"];
        var rows = run.Phases.Select(phase => new[] {
            phase.Cycle.ToString(CultureInfo.InvariantCulture), phase.Test, phase.State,
            Format(phase.ElapsedSeconds), phase.Verified.ToString(CultureInfo.InvariantCulture), phase.Errors.ToString(CultureInfo.InvariantCulture),
            phase.BytesWritten.ToString(CultureInfo.InvariantCulture), phase.BytesVerified.ToString(CultureInfo.InvariantCulture),
            Format(phase.WriteBytesPerSecond / 1_000_000), Format(phase.ReadBytesPerSecond / 1_000_000),
            phase.EngineVersion ?? "", phase.GpuGraphics?.Renderer ?? "", phase.GpuGraphics?.RayTracing?.ToString() ?? "",
            phase.GpuGraphics?.RayTracingNote ?? "",
            string.Join(" / ", (phase.GpuRenderers ?? []).Select(item =>
                $"{item.Renderer}: {item.State}, {item.Verified} checked, {item.Errors} errors" + (item.Reason is null ? "" : $" ({item.Reason})"))),
            phase.Metrics?.TransientCycles?.ToString(CultureInfo.InvariantCulture) ?? "",
            phase.Metrics?.TransientOnSeconds is long on && phase.Metrics.TransientOffSeconds is long off ? $"{on} / {off}" : "",
            phase.Metrics?.CpuChecks?.ToString(CultureInfo.InvariantCulture) ?? "",
            phase.Metrics?.GpuChecks?.ToString(CultureInfo.InvariantCulture) ?? "",
            phase.Reason ?? "",
        });
        string[] summary = ["ADLINK Stress Test", $"Run {run.RunId:D}",
            $"Started {run.StartedAt:O}", $"Finished {run.FinishedAt:O}", $"Result {run.State} {run.Reason}",
            $"Tests {string.Join(", ", run.Configuration.Tests)} · {run.Configuration.DurationMin} min × {run.Configuration.Cycles} cycle(s)",
            $"Windows hardware event log: {run.HardwareEvents?.Status ?? "unavailable"}"];
        var events = (run.HardwareEvents?.Events ?? []).Select(item =>
            $"{item.At:O} {item.Provider} {item.Id} {item.Severity} (record {item.RecordId}, phase {item.PhaseId?.ToString() ?? "unassigned"})");
        summary = summary.Concat(events).ToArray();
        if (format == "txt") return string.Join(Environment.NewLine, summary.Concat(new[] { "", string.Join('\t', headings) })
            .Concat(rows.Select(row => string.Join('\t', row.Select(value => value.Replace('\r', ' ').Replace('\n', ' ').Replace('\t', ' '))))));
        if (format != "html") throw new StressException("invalid_format", "Use HTML, TXT or JSON.");
        return "<!doctype html><html lang=\"en\"><meta charset=\"utf-8\"><title>ADLINK Stress Test</title>" +
            "<style>body{font:15px system-ui;margin:2rem;color:#17304a}table{border-collapse:collapse}th,td{text-align:left;padding:.65rem;border-bottom:1px solid #ced9e6}</style>" +
            $"<h1>{summary[0]}</h1>" + string.Concat(summary.Skip(1).Select(line => $"<p>{WebUtility.HtmlEncode(line)}</p>")) +
            "<table><thead>" + Row("th", headings) + "</thead><tbody>" +
            string.Concat(rows.Select(row => Row("td", row))) + "</tbody></table></html>";
    }

    private static string Row(string tag, IEnumerable<string> values) =>
        "<tr>" + string.Concat(values.Select(value => $"<{tag}>{WebUtility.HtmlEncode(value)}</{tag}>")) + "</tr>";

    private static string Format(double? value) => value?.ToString("F2", CultureInfo.InvariantCulture) ?? "";
}
