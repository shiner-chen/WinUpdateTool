using System.Text.Json;

namespace Adlink.Stress;

internal sealed class RunStore(string directory)
{
    private string CurrentPath => Path.Combine(directory, "current.json");
    private string RunPath(Guid runId) => Path.Combine(directory, $"{runId:D}.json");
    internal StressRun? Current() => ReadFile(CurrentPath);
    internal RunDetails Details(StressRun run) => RunDetailReader.Read(directory, run);
    internal StressRun? Read(Guid runId) => ReadFile(RunPath(runId));

    internal IReadOnlyList<StressRun> History()
    {
        if (!Directory.Exists(directory)) return [];
        var history = new List<StressRun>();
        foreach (string path in Directory.EnumerateFiles(directory, "*.json"))
        {
            if (!Guid.TryParseExact(Path.GetFileNameWithoutExtension(path), "D", out var id)) continue;
            try
            {
                if (ReadFile(path) is { FinishedAt: not null } run && run.RunId == id) history.Add(run);
            }
            catch (JsonException error) { Console.Error.WriteLine(error.Message); }
        }
        return history.OrderByDescending(item => item.StartedAt).Take(30).ToArray();
    }

    internal StressRun? Recover(DateTimeOffset now)
    {
        var snapshot = Current();
        if (snapshot?.State is not ("starting" or "running" or "stopping"))
        {
            if (snapshot?.FinishedAt is not null && !File.Exists(RunPath(snapshot.RunId))) WriteAtomic(RunPath(snapshot.RunId), snapshot);
            return snapshot;
        }
        var phases = snapshot.Phases.Select(phase => phase.State switch
        {
            "running" => phase with { State = "interrupted", Reason = "controller_exited", FinishedAt = now },
            "queued" => phase with { State = "skipped", Reason = "not_run", FinishedAt = now },
            _ => phase,
        }).ToArray();
        snapshot = snapshot with { State = "interrupted", Reason = "controller_exited", FinishedAt = now,
            CurrentPhaseId = null, Phases = phases };
        Save(snapshot);
        return snapshot;
    }

    internal void Save(StressRun snapshot)
    {
        Directory.CreateDirectory(directory);
        WriteAtomic(CurrentPath, snapshot);
        if (snapshot.FinishedAt is not null) WriteAtomic(RunPath(snapshot.RunId), snapshot);
    }

    internal void Append(StressRun run, Guid phaseId, DateTimeOffset at, WorkloadEvent evidence)
    {
        var path = Path.Combine(directory, $"{run.RunId:D}.ndjson");
        using var stream = new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.Read);
        JsonSerializer.Serialize(stream, new { phase_id = phaseId, at, evidence }, Protocol.Json);
        stream.WriteByte((byte)'\n');
        stream.Flush(flushToDisk: true);
    }

    internal void AppendTelemetry(Guid runId, Guid phaseId, DateTimeOffset at, TelemetryObservation sample)
    {
        var path = Path.Combine(directory, $"{runId:D}.telemetry.ndjson");
        using var stream = new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.Read);
        JsonSerializer.Serialize(stream, new { phase_id = phaseId, at, sample }, Protocol.Json);
        stream.WriteByte((byte)'\n');
    }

    private static StressRun? ReadFile(string path)
    {
        try
        {
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
            return JsonSerializer.Deserialize<StressRun>(stream, Protocol.Json);
        }
        catch (FileNotFoundException) { return null; }
        catch (DirectoryNotFoundException) { return null; }
    }

    private static void WriteAtomic(string path, StressRun snapshot)
    {
        var temporary = $"{path}.{Guid.NewGuid():N}.tmp";
        try
        {
            using (var stream = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write))
            {
                JsonSerializer.Serialize(stream, snapshot, Protocol.Json);
                stream.Flush(flushToDisk: true);
            }
            File.Move(temporary, path, overwrite: true);
        }
        finally { File.Delete(temporary); }
    }
}
