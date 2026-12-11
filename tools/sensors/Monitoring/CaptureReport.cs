using System.Globalization;
using System.Net;
using System.Text;

namespace Adlink.Sensors.Monitoring;

internal static class CaptureReport
{
    internal static readonly string[] Formats = ["html", "csv", "frames.csv"];
    private static readonly CultureInfo Invariant = CultureInfo.InvariantCulture;

    public static void Write(CaptureInfo capture, Func<IEnumerable<CaptureEntry>> entries, Func<string, string> destination, string? format)
    {
        var devices = new Dictionary<string, MonitorDevice>(StringComparer.Ordinal);
        var frameGroups = new Dictionary<(int Pid, long Started, string Chain), FrameGroup>();
        var sampleCount = 0;
        var validSampleCount = 0;
        foreach (var entry in entries())
        {
            if (entry.Devices is not null)
                foreach (var device in entry.Devices) devices[device.Id] = device;
            if (entry.Readings is not null)
            {
                sampleCount++;
                if (entry.Readings.Any(CaptureSession.IsValid)) validSampleCount++;
            }
            if (entry.Frames is null) continue;
            foreach (var frame in entry.Frames)
            {
                var key = (frame.TargetPid, frame.TargetStartedAtMs, frame.SwapChain);
                if (!frameGroups.TryGetValue(key, out var group))
                    frameGroups[key] = group = new FrameGroup(frame, $"swap-chain-{frameGroups.Count + 1}");
                group.Add(frame);
            }
        }

        var aliases = new Dictionary<string, string>(StringComparer.Ordinal);
        if (format is null or "csv") Replace(destination("csv"), writer => WriteCsv(writer, entries(), devices, aliases), bom: true);
        if (format is null or "html") Replace(destination("html"), writer =>
            WriteHtml(writer, capture, entries(), devices, frameGroups, sampleCount, validSampleCount));
        if (frameGroups.Count > 0 && (format is null or "frames.csv"))
            Replace(destination("frames.csv"), writer => WriteFrames(writer, entries(), frameGroups), bom: true);
    }

    public static void Replace(string destination, Action<StreamWriter> write, bool bom = false)
    {
        var temporary = destination + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            using (var stream = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                using var writer = new StreamWriter(stream, new UTF8Encoding(bom), leaveOpen: true);
                write(writer);
                writer.Flush();
                stream.Flush(flushToDisk: true);
            }
            File.Move(temporary, destination, overwrite: true);
        }
        finally
        {
            try { if (File.Exists(temporary)) File.Delete(temporary); }
            catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { }
        }
    }

    private static void WriteCsv(TextWriter writer, IEnumerable<CaptureEntry> entries, IReadOnlyDictionary<string, MonitorDevice> devices,
        Dictionary<string, string> aliases)
    {
        writer.WriteLine("sample_at_ms,reading_at_ms,metric_id,device_id,device_name,value,unit,source,status");
        foreach (var entry in entries)
        {
            if (entry.Readings is null) continue;
            foreach (var reading in entry.Readings)
            {
                if (!aliases.TryGetValue(reading.DeviceId, out var id)) aliases[reading.DeviceId] = id = $"device-{aliases.Count + 1}";
                Csv(writer, Number(entry.SampledAtMs), Number(reading.SampledAtMs), Cell(reading.MetricId), id,
                    Cell(DeviceName(devices, reading.DeviceId)), Number(reading.Value), Cell(reading.Unit), Cell(reading.Source), Cell(reading.Status));
            }
        }
    }

    private static void WriteFrames(TextWriter writer, IEnumerable<CaptureEntry> entries,
        IReadOnlyDictionary<(int Pid, long Started, string Chain), FrameGroup> groups)
    {
        writer.WriteLine("sample_at_ms,source_qpc,pid,process,process_started_at_ms,swap_chain,displayed_interval_ms,cpu_frame_time_ms,frame_type,animation_error_ms,gpu_busy_ms,display_latency_ms,source");
        foreach (var entry in entries)
        {
            if (entry.Frames is null) continue;
            foreach (var frame in entry.Frames)
            {
                Csv(writer, Number(frame.SampledAtMs), Number(frame.SourceQpc), Number(frame.TargetPid), Cell(frame.TargetName),
                    Number(frame.TargetStartedAtMs), groups[(frame.TargetPid, frame.TargetStartedAtMs, frame.SwapChain)].ChainAlias,
                    Number(frame.FrameTimeMs), Number(frame.CpuFrameTimeMs), Cell(frame.FrameType), Number(frame.AnimationErrorMs),
                    Number(frame.GpuBusyMs), Number(frame.DisplayLatencyMs), "PresentMon");
            }
        }
    }

    private static void WriteHtml(TextWriter writer, CaptureInfo capture, IEnumerable<CaptureEntry> entries,
        IReadOnlyDictionary<string, MonitorDevice> devices, IReadOnlyDictionary<(int Pid, long Started, string Chain), FrameGroup> frameGroups,
        int sampleCount, int validSampleCount)
    {
        var groups = new Dictionary<(string Metric, string Device, string Unit, string Source), MetricGroup>();
        var captureEnd = capture.EndedAtMs ?? capture.StartedAtMs + capture.DurationMs;
        var span = Math.Max(1, captureEnd - capture.StartedAtMs);
        foreach (var entry in entries)
        {
            if (entry.Readings is not null)
            {
                foreach (var reading in entry.Readings)
                {
                    var key = (reading.MetricId, reading.DeviceId, reading.Unit, reading.Source);
                    if (!groups.TryGetValue(key, out var group)) groups[key] = group = new MetricGroup(span);
                    group.Add(reading, entry.SampledAtMs - capture.StartedAtMs);
                }
            }
            if (entry.Frames is null) continue;
            foreach (var frame in entry.Frames)
                frameGroups[(frame.TargetPid, frame.TargetStartedAtMs, frame.SwapChain)].AddLowCandidate(frame);
        }

        writer.WriteLine("""
            <!doctype html><html lang="zh-CN"><meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
            <title>ADLINK 系统监测报告</title>
            <style>
            body{font:16px/1.5 system-ui,sans-serif;color:#202b35;background:#fff;margin:2rem auto;padding:0 1rem;max-width:80rem}
            table{width:100%;border-collapse:collapse}th,td{text-align:left;padding:.5rem;border-bottom:1px solid #dce3e9;overflow-wrap:anywhere}
            th{background:#f2f6f9}td svg{display:block;width:10rem;max-width:100%;height:2.3rem}dd{margin:0 0 .5rem}code{font:inherit}
            </style>
            <h1>ADLINK 系统监测报告</h1>
            """);
        writer.WriteLine($"<dl><dt>机型</dt><dd>{Html(capture.Model)}</dd><dt>开始时间（UTC）</dt><dd>{Date(capture.StartedAtMs)}</dd><dt>结束时间（UTC）</dt><dd>{Date(capture.EndedAtMs)}</dd><dt>含有效读数的采样</dt><dd>{validSampleCount} / {sampleCount}</dd></dl>");
        writer.WriteLine("<h2>指标</h2><table><thead><tr><th>指标</th><th>设备</th><th>单位</th><th>来源</th><th>最小</th><th>平均</th><th>最大</th><th>有效 / 总计</th><th>趋势</th></tr></thead><tbody>");
        foreach (var (key, group) in groups.OrderBy(pair => pair.Key.Metric).ThenBy(pair => pair.Key.Device))
        {
            writer.Write($"<tr><td>{Html(key.Metric)}</td><td>{Html(DeviceName(devices, key.Device))}</td><td>{Html(key.Unit)}</td><td>{Html(key.Source)}</td>");
            writer.Write($"<td>{Summary(group.Valid > 0 ? group.Minimum : null)}</td><td>{Summary(group.Valid > 0 ? group.Average : null)}</td><td>{Summary(group.Valid > 0 ? group.Maximum : null)}</td><td>{group.Valid} / {group.Count}</td><td>");
            group.WriteTrend(writer);
            writer.WriteLine("</td></tr>");
        }
        writer.WriteLine("</tbody></table>");
        if (frameGroups.Count > 0)
        {
            writer.WriteLine("<h2>PresentMon 帧率</h2><table><thead><tr><th>进程</th><th>PID</th><th>进程启动（UTC）</th><th>交换链</th><th>FPS</th><th>1% low</th><th>0.1% low</th><th>有效 / 总计</th><th>生成帧</th></tr></thead><tbody>");
            foreach (var group in frameGroups.Values)
                writer.WriteLine($"<tr><td>{Html(group.TargetName)}</td><td>{group.TargetPid}</td><td>{Date(group.TargetStartedAtMs)}</td><td>{group.ChainAlias}</td><td>{Summary(group.Fps)}</td><td>{Summary(group.Low1Pct)}</td><td>{Summary(group.Low01Pct)}</td><td>{group.Valid} / {group.Count}</td><td>{(group.Generated.HasValue ? Number(group.Generated) : "—")}</td></tr>");
            writer.WriteLine("</tbody></table>");
        }
        writer.WriteLine("</html>");
    }

    private static string? DeviceName(IReadOnlyDictionary<string, MonitorDevice> devices, string id) =>
        devices.TryGetValue(id, out var device) ? device.Name : null;
    private static string Html(string? value) => WebUtility.HtmlEncode(string.IsNullOrEmpty(value) ? "—" : value);
    private static string Date(long? timestamp) => timestamp.HasValue ? DateTimeOffset.FromUnixTimeMilliseconds(timestamp.Value).ToString("u", Invariant) : "—";
    private static string Number(long? value) => value?.ToString(Invariant) ?? "";
    private static string Number(double? value) => value?.ToString("R", Invariant) ?? "";
    private static string Summary(double? value) => value?.ToString("0.######", Invariant) ?? "—";

    private static string Cell(string? value)
    {
        if (string.IsNullOrEmpty(value)) return "";
        // Excel may skip leading whitespace and treat the remaining text as a formula.
        var first = value.AsSpan().TrimStart();
        if (value[0] is '\t' or '\r' or '\n' || (!first.IsEmpty && first[0] is '=' or '+' or '-' or '@' or '＝' or '＋' or '－' or '＠')) value = "'" + value;
        return value.IndexOfAny([',', '"', '\r', '\n']) >= 0 ? '"' + value.Replace("\"", "\"\"") + '"' : value;
    }

    private static void Csv(TextWriter writer, params string[] cells) => writer.WriteLine(string.Join(',', cells));

    private sealed class MetricGroup(long span)
    {
        private readonly (double? Min, double? Max, bool Missing)[] trend = new (double?, double?, bool)[Math.Clamp(span / 1_000, 2, 150)];
        public int Count { get; private set; }
        public int Valid { get; private set; }
        public double Minimum { get; private set; } = double.PositiveInfinity;
        public double Maximum { get; private set; } = double.NegativeInfinity;
        public double Average { get; private set; }

        public void Add(Reading reading, long relativeTime)
        {
            Count++;
            var slot = (int)Math.Clamp(relativeTime * (double)trend.Length / span, 0, trend.Length - 1);
            ref var point = ref trend[slot];
            if (!CaptureSession.IsValid(reading))
            {
                point.Missing = true;
                return;
            }
            var value = reading.Value!.Value;
            Valid++;
            Minimum = Math.Min(Minimum, value);
            Maximum = Math.Max(Maximum, value);
            Average += (value - Average) / Valid;
            point.Min = Math.Min(point.Min ?? value, value);
            point.Max = Math.Max(point.Max ?? value, value);
        }

        public void WriteTrend(TextWriter writer)
        {
            if (Valid == 0) return;
            writer.Write("<svg viewBox=\"0 0 150 37\" role=\"img\" aria-label=\"采样趋势\"><path fill=\"none\" stroke=\"#286e9d\" d=\"");
            var isContinuous = false;
            for (var index = 0; index < trend.Length; index++)
            {
                var point = trend[index];
                if (point.Min is null)
                {
                    isContinuous = false;
                    continue;
                }
                var x = 149d * index / (trend.Length - 1);
                var low = Y(point.Min.Value);
                var high = Y(point.Max!.Value);
                writer.Write($"{(isContinuous && !point.Missing ? 'L' : 'M')}{Summary(x)} {Summary(low)}L{Summary(x + 0.35)} {Summary(high)}");
                isContinuous = !point.Missing;
            }
            writer.Write("\" /></svg>");
        }

        private double Y(double value) => Maximum > Minimum ? 35 - 33 * (value - Minimum) / (Maximum - Minimum) : 18;
    }

    private sealed class FrameGroup(FrameSample sample, string chainAlias)
    {
        private PriorityQueue<double, double>? slowest;
        private double total;
        public string TargetName { get; } = sample.TargetName;
        public int TargetPid { get; } = sample.TargetPid;
        public long TargetStartedAtMs { get; } = sample.TargetStartedAtMs;
        public string ChainAlias { get; } = chainAlias;
        public int Count { get; private set; }
        public int Valid { get; private set; }
        public int? Generated { get; private set; }
        public double? Fps => Valid > 0 ? PresentMonTracker.FramesPerSecond(Valid, total) : null;
        public double? Low1Pct => Low(100);
        public double? Low01Pct => Low(1_000);

        public void Add(FrameSample frame)
        {
            Count++;
            if (frame.FrameTimeMs is not > 0) return;
            Valid++;
            total += frame.FrameTimeMs.Value;
            if (frame.FrameType is not null) Generated = (Generated ?? 0) + (frame.IsGenerated ? 1 : 0);
        }

        public void AddLowCandidate(FrameSample frame)
        {
            var keep = PresentMonTracker.SlowestCount(Valid, 100);
            if (keep == 0 || frame.FrameTimeMs is not > 0) return;
            slowest ??= new PriorityQueue<double, double>();
            var duration = frame.FrameTimeMs.Value;
            if (slowest.Count < keep) slowest.Enqueue(duration, duration);
            else slowest.EnqueueDequeue(duration, duration);
        }

        private double? Low(int divisor)
        {
            var count = PresentMonTracker.SlowestCount(Valid, divisor);
            if (count == 0 || slowest is null) return null;
            var duration = slowest.UnorderedItems.Select(item => item.Element).OrderDescending().Take(count).Sum();
            return PresentMonTracker.FramesPerSecond(count, duration);
        }
    }
}
