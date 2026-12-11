using System.Text;
using System.Text.Json;
using Microsoft.Win32;

namespace Adlink.Sensors.Monitoring;

public sealed record CaptureStatus(
    string State, string? Id, long? StartedAtMs, long? DeadlineAtMs, long? EndedAtMs,
    long DurationMs, long ElapsedMs, long RemainingMs, int SampleCount, int ValidSampleCount,
    string? Error, IReadOnlyList<string> Formats);

internal sealed record CaptureInfo(
    string Id, string? Model, long StartedAtMs, long DurationMs, string State,
    long? EndedAtMs = null, long? ElapsedMs = null, string? ExportError = null);

internal sealed record CaptureEntry(
    long SampledAtMs, IReadOnlyList<Reading>? Readings = null,
    IReadOnlyList<MonitorDevice>? Devices = null, IReadOnlyList<FrameSample>? Frames = null);

public sealed class CaptureSession : IDisposable
{
    private readonly string directory;
    private readonly TimeProvider clock;
    private readonly object gate = new();
    private CaptureInfo? info;
    private CaptureHistory? history;
    private StreamWriter? journal;
    private Task? exporter;
    private long started;
    private long flushed;
    private long? lastSampleAtMs;
    private int sampleCount;
    private int validSampleCount;
    private bool disposed;
    private string? error;
    private readonly Dictionary<string, MonitorDevice> knownDevices = new(StringComparer.Ordinal);

    public CaptureSession(string reportDirectory, TimeProvider? clock = null)
    {
        directory = Path.GetFullPath(reportDirectory);
        this.clock = clock ?? TimeProvider.System;
        RecoverLatest();
    }

    public static string DefaultReportDirectory() => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments, Environment.SpecialFolderOption.DoNotVerify), "ADLINK Maintenance Tool", "Monitor Reports");

    public bool IsActive { get { lock (gate) return journal is not null || exporter is not null; } }
    public bool IsRunning { get { lock (gate) return journal is not null; } }

    public CaptureStatus State()
    {
        lock (gate)
        {
            if (info is null) return new("idle", null, null, null, null, 0, 0, 0, 0, 0, error, []);
            var elapsed = info.ElapsedMs ?? Elapsed();
            var remaining = IsRunning ? Math.Max(0, info.DurationMs - elapsed) : 0;
            var state = exporter is not null ? "writing" : error is null ? info.State : "export_failed";
            return new(state, info.Id, info.StartedAtMs, info.StartedAtMs + info.DurationMs,
                info.EndedAtMs, info.DurationMs, elapsed, remaining, sampleCount, validSampleCount,
                error, CaptureReport.Formats.Where(format => IsOrdinaryFile(ReportPath(info.Id, format))).ToArray());
        }
    }

    public CaptureStatus Start(int minutes, string? model)
    {
        if (minutes is not (1 or 5 or 15 or 30 or 60)) throw new ArgumentException("Unsupported capture duration.", nameof(minutes));
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(disposed, this);
            FinishExport();
            if (IsActive) throw new InvalidOperationException("A capture is already in progress.");
            var next = new CaptureInfo(Guid.NewGuid().ToString("N"), string.IsNullOrWhiteSpace(model) ? WindowsModel() : model, Now(), minutes * 60_000L, "running");
            Directory.CreateDirectory(directory);
            Directory.CreateDirectory(JournalDirectory(next.Id));
            var stream = new FileStream(JournalPath(next.Id), FileMode.CreateNew, FileAccess.Write, FileShare.Read);
            try
            {
                SaveInfo(next);
            }
            catch
            {
                stream.Dispose();
                throw;
            }
            journal = new StreamWriter(stream, new UTF8Encoding(false));
            info = next;
            history = new CaptureHistory(next);
            started = flushed = clock.GetTimestamp();
            lastSampleAtMs = null;
            sampleCount = validSampleCount = 0;
            knownDevices.Clear();
            error = null;
            return State();
        }
    }

    public CaptureStatus Stop()
    {
        lock (gate)
        {
            Tick();
            if (IsRunning) Close("stopped", export: true);
            return State();
        }
    }

    public void Tick()
    {
        lock (gate)
        {
            FinishExport();
            if (IsRunning && Elapsed() >= info!.DurationMs)
            {
                Close("complete", export: true);
            }
        }
    }

    public void Append(long sampledAtMs, IReadOnlyList<Reading> readings, IReadOnlyList<MonitorDevice> devices)
    {
        lock (gate)
        {
            if (!IsRunning) return;
            if (Elapsed() >= info!.DurationMs)
            {
                Close("complete", export: true);
                return;
            }
            var changedDevices = new List<MonitorDevice>();
            foreach (var device in devices)
            {
                if (knownDevices.TryGetValue(device.Id, out var earlier) && earlier == device) continue;
                changedDevices.Add(device);
                knownDevices[device.Id] = device;
            }
            var entry = new CaptureEntry(sampledAtMs, readings, changedDevices);
            if (Write(entry)) Track(entry);
        }
    }

    public void AppendFrames(IReadOnlyList<FrameSample> frames)
    {
        lock (gate)
        {
            if (!IsRunning || frames.Count == 0) return;
            var inWindow = frames.Where(frame => frame.SampledAtMs >= info!.StartedAtMs &&
                frame.SampledAtMs < info.StartedAtMs + info.DurationMs).ToArray();
            if (inWindow.Length == 0) return;
            var entry = new CaptureEntry(inWindow.Max(frame => frame.SampledAtMs), Frames: inWindow);
            if (Write(entry)) Track(entry);
        }
    }

    private bool Write(CaptureEntry entry)
    {
        try
        {
            journal!.WriteLine(JsonSerializer.Serialize(entry, Protocol.Json));
            if (clock.GetElapsedTime(flushed) >= TimeSpan.FromSeconds(5)) Flush();
            return true;
        }
        catch (Exception exception) when (IsFileError(exception))
        {
            Close("interrupted", export: false, issue: exception.Message);
            return false;
        }
    }

    private void Track(CaptureEntry entry)
    {
        lastSampleAtMs = Math.Max(lastSampleAtMs ?? entry.SampledAtMs, entry.SampledAtMs);
        if (entry.Readings is null) return;
        sampleCount++;
        if (entry.Readings.Any(IsValid)) validSampleCount++;
        history?.Add(entry);
    }

    public (TimeWindow Window, IReadOnlyList<MetricSeries> Series) WindowHistory()
    {
        lock (gate)
        {
            var end = info?.EndedAtMs ?? Now();
            return (new TimeWindow(info?.StartedAtMs ?? end, end), history?.Series() ?? []);
        }
    }

    public CaptureStatus Export(string id, string? format = null)
    {
        CheckId(id);
        if (format is not null) CheckFormat(format);
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(disposed, this);
            FinishExport();
            if (IsActive) throw new InvalidOperationException("A capture or export is in progress.");
            var saved = LoadInfo(id);
            if (saved.State == "running") saved = Interrupted(saved, ReadEntries(JournalPath(id)).LastOrDefault()?.SampledAtMs);
            if (info?.Id != id) LoadHistory(saved);
            info = saved;
            BeginExport(saved, format);
            return State();
        }
    }

    public string ResolveReport(string id, string format)
    {
        CheckId(id);
        CheckFormat(format);
        var path = ReportPath(id, format);
        if (!IsOrdinaryFile(InfoPath(id)) || !IsOrdinaryFile(path)) throw new FileNotFoundException("The requested monitor report is unavailable.");
        return path;
    }

    private void Close(string terminalState, bool export, string? issue = null)
    {
        try { Flush(); }
        catch (Exception exception) when (IsFileError(exception)) { issue ??= exception.Message; }
        try { journal?.Dispose(); }
        catch (Exception exception) when (IsFileError(exception)) { issue ??= exception.Message; }
        journal = null;
        var current = info!;
        var elapsed = Math.Min(current.DurationMs, Elapsed());
        var ended = terminalState == "complete" ? current.StartedAtMs + current.DurationMs : Math.Max(lastSampleAtMs ?? current.StartedAtMs, Now());
        info = current with
        {
            State = issue is null ? terminalState : "interrupted", EndedAtMs = ended, ElapsedMs = elapsed, ExportError = issue,
        };
        try { SaveInfo(info); }
        catch (Exception exception) when (IsFileError(exception)) { issue ??= exception.Message; }
        error = issue;
        if (export && error is null) BeginExport(info, null);
    }

    private void BeginExport(CaptureInfo record, string? format)
    {
        error = null;
        var source = JournalPath(record.Id);
        exporter = Task.Run(() => CaptureReport.Write(record, () => ReadEntries(source),
            output => ReportPath(record.Id, output), format));
    }

    private void FinishExport()
    {
        if (exporter is not { IsCompleted: true } finished) return;
        exporter = null;
        try { finished.GetAwaiter().GetResult(); }
        catch (Exception exception) { error = exception.Message; }
        try
        {
            info = info! with { ExportError = error };
            SaveInfo(info);
        }
        catch (Exception exception) when (IsFileError(exception)) { error ??= exception.Message; }
    }

    private void RecoverLatest()
    {
        var records = Path.Combine(directory, ".recordings");
        if (!Directory.Exists(records)) return;
        try
        {
            // The ID is random. Use the recorded start time so re-exporting an older recording
            // cannot promote it to the latest recording on restart.
            CaptureInfo? newest = null;
            foreach (var folder in Directory.EnumerateDirectories(records))
            {
                var id = Path.GetFileName(folder);
                if (!Guid.TryParseExact(id, "N", out _) || !IsOrdinaryFile(InfoPath(id))) continue;
                try
                {
                    var candidate = LoadInfo(id);
                    if (newest is null || candidate.StartedAtMs > newest.StartedAtMs) newest = candidate;
                }
                catch (Exception exception) when (IsFileError(exception) || exception is JsonException) { }
            }
            if (newest is null) return;
            LoadHistory(newest);
            info = newest;
            if (newest.State == "running")
            {
                info = Interrupted(newest, lastSampleAtMs);
                SaveInfo(info);
            }
            error = info.ExportError;
        }
        catch (Exception exception) when (IsFileError(exception)) { error = exception.Message; }
    }

    private void LoadHistory(CaptureInfo saved)
    {
        history = new CaptureHistory(saved);
        sampleCount = validSampleCount = 0;
        lastSampleAtMs = null;
        foreach (var entry in ReadEntries(JournalPath(saved.Id))) Track(entry);
    }

    private static CaptureInfo Interrupted(CaptureInfo record, long? sampledAtMs)
    {
        var end = Math.Max(record.StartedAtMs, sampledAtMs ?? record.StartedAtMs);
        return record with { State = "interrupted", EndedAtMs = end, ElapsedMs = Math.Min(record.DurationMs, end - record.StartedAtMs) };
    }

    private CaptureInfo LoadInfo(string id)
    {
        if (!IsOrdinaryFile(InfoPath(id)) || !IsOrdinaryFile(JournalPath(id))) throw new FileNotFoundException("The requested capture is unavailable.");
        var saved = JsonSerializer.Deserialize<CaptureInfo>(File.ReadAllText(InfoPath(id)), Protocol.Json);
        if (saved is null || saved.Id != id || saved.DurationMs is < 60_000 or > 3_600_000) throw new InvalidDataException("Invalid monitor capture metadata.");
        return saved;
    }

    private void SaveInfo(CaptureInfo saved) => CaptureReport.Replace(InfoPath(saved.Id),
        writer => writer.Write(JsonSerializer.Serialize(saved, Protocol.Json)));

    private static IEnumerable<CaptureEntry> ReadEntries(string path)
    {
        if (!IsOrdinaryFile(path)) yield break;
        foreach (var line in File.ReadLines(path))
        {
            CaptureEntry? entry;
            try { entry = JsonSerializer.Deserialize<CaptureEntry>(line, Protocol.Json); }
            catch (JsonException) { continue; } // A process can leave a partially written final line.
            if (entry is not null) yield return entry;
        }
    }

    private void Flush()
    {
        if (journal is null) return;
        journal.Flush();
        ((FileStream)journal.BaseStream).Flush(flushToDisk: true);
        flushed = clock.GetTimestamp();
    }

    public void Dispose()
    {
        lock (gate)
        {
            if (disposed) return;
            disposed = true;
            if (IsRunning) Close("interrupted", export: false);
            FinishExport();
        }
    }

    private static string? WindowsModel()
    {
        if (!OperatingSystem.IsWindows()) return null;
        try
        {
            return Registry.GetValue(@"HKEY_LOCAL_MACHINE\HARDWARE\DESCRIPTION\System\BIOS", "SystemProductName", null) as string;
        }
        catch (Exception exception) when (IsFileError(exception) || exception is System.Security.SecurityException) { return null; }
    }

    internal static bool IsValid(Reading reading) => reading.Status == "read" && reading.Value is double value && double.IsFinite(value);
    private static bool IsFileError(Exception exception) => exception is IOException or UnauthorizedAccessException;
    private static void CheckId(string id)
    {
        if (!Guid.TryParseExact(id, "N", out var parsed) || parsed.ToString("N") != id)
            throw new ArgumentException("Invalid monitor capture ID.", nameof(id));
    }

    private static void CheckFormat(string format)
    {
        if (!CaptureReport.Formats.Contains(format)) throw new ArgumentException("Unsupported monitor report format.", nameof(format));
    }

    private string JournalDirectory(string id) => Path.Combine(directory, ".recordings", id);
    private string JournalPath(string id) => Path.Combine(JournalDirectory(id), "samples.ndjson");
    private string InfoPath(string id) => Path.Combine(JournalDirectory(id), "capture.json");
    private string ReportPath(string id, string format) => Path.Combine(directory, $"monitor-{id}.{format}");
    private long Now() => clock.GetUtcNow().ToUnixTimeMilliseconds();
    private long Elapsed() => Math.Max(0, (long)clock.GetElapsedTime(started).TotalMilliseconds);

    private static bool IsOrdinaryFile(string path)
    {
        if (!File.Exists(path)) return false;
        try { return (File.GetAttributes(path) & (FileAttributes.ReparsePoint | FileAttributes.Directory)) == 0; }
        catch (Exception exception) when (IsFileError(exception)) { return false; }
    }
}

internal sealed class CaptureHistory(CaptureInfo capture)
{
    private readonly long bucketDuration = Math.Max(1_000, capture.DurationMs / 720);
    private readonly Dictionary<(string Metric, string Device), SortedDictionary<long, Bucket>> groups = [];
    private IReadOnlyList<MetricSeries>? cached;

    public void Add(CaptureEntry entry)
    {
        var bucketNumber = Math.Clamp(entry.SampledAtMs - capture.StartedAtMs, 0, capture.DurationMs) / bucketDuration;
        foreach (var reading in entry.Readings!)
        {
            var key = (reading.MetricId, reading.DeviceId);
            if (!groups.TryGetValue(key, out var buckets)) groups[key] = buckets = [];
            if (!buckets.TryGetValue(bucketNumber, out var bucket)) buckets[bucketNumber] = bucket = new Bucket();
            bucket.Add(reading with { SampledAtMs = entry.SampledAtMs }, entry.SampledAtMs);
        }
        cached = null;
    }

    public IReadOnlyList<MetricSeries> Series() => cached ??= groups.Select(pair => new MetricSeries(
        pair.Key.Metric, pair.Key.Device, pair.Value.Values.SelectMany(bucket => bucket.Readings()).ToArray())).ToArray();

    private sealed class Bucket
    {
        private (Reading Reading, long Timestamp)? low;
        private (Reading Reading, long Timestamp)? high;
        private (Reading Reading, long Timestamp)? missing;
        private (Reading Reading, long Timestamp)? last;

        public void Add(Reading reading, long timestamp)
        {
            var item = (reading, timestamp);
            last = item;
            if (!CaptureSession.IsValid(reading))
            {
                missing ??= item;
                return;
            }
            if (low is null || reading.Value < low.Value.Reading.Value) low = item;
            if (high is null || reading.Value > high.Value.Reading.Value) high = item;
        }

        public IEnumerable<Reading> Readings() => new[] { low, high, missing, last }
            .OfType<(Reading Reading, long Timestamp)>().Distinct().OrderBy(item => item.Timestamp).Select(item => item.Reading);
    }
}
