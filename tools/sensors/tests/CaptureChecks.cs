using Adlink.Sensors.Monitoring;

internal static class CaptureChecks
{
    public static async Task Run(string area)
    {
        if (area == "fps")
        {
            CheckFps();
            return;
        }

        var directory = Path.Combine(Path.GetTempPath(), "adlink-monitor-" + Guid.NewGuid().ToString("N"));
        try
        {
            var clock = new TestClock();
            using var capture = new CaptureSession(directory, clock);
            var started = capture.Start(1, "Fixture <Board>");
            var id = started.Id!;
            Throws<InvalidOperationException>(() => capture.Start(15, null), "Concurrent recording starts must be rejected.");
            var device = new MonitorDevice("device-with-serial-123456", "cpu", "=<Fixture>&");
            for (var index = 0; index < 60; index++)
            {
                var now = clock.GetUtcNow().ToUnixTimeMilliseconds();
                double? value = index switch { 0 => 0, 42 => 120, 15 => null, _ => 10 };
                capture.Append(now, [new Reading("cpu_usage", device.Id, value, "%", "Fixture", now - 50, value.HasValue ? "read" : "timeout")], [device]);
                clock.Advance(TimeSpan.FromSeconds(1));
            }
            var frames = Enumerable.Range(0, 1000).Select(index => new FrameSample(
                index * 16L, 1_000_000 + index * 16L, 17, "=Fixture, Test.exe", -1000, "0xCAFE",
                index == 999 ? 40 : 10, 10, index == 500 ? "Intel XeSS-FG" : "Application", null, null, null)).ToArray();
            capture.AppendFrames([.. frames, frames[0] with { SampledAtMs = 60_000 }]);
            capture.Tick();
            await Settled(capture);
            var complete = capture.State();
            Check(complete.State == "complete" && complete.SampleCount == 60 && complete.ValidSampleCount == 59, "Monotonic deadline, sample count and coverage");
            var csv = File.ReadAllText(capture.ResolveReport(id, "csv"));
            Check(File.ReadLines(capture.ResolveReport(id, "csv")).Count() == 61 && csv.Contains("'=<Fixture>&") && csv.Contains(",,%,Fixture,timeout"), "CSV retains all samples, blank values and formula-safe names");
            Check(csv.Contains("1000,950,cpu_usage") && !csv.Contains(device.Id), "CSV preserves actual reading time and omits the underlying hardware identifier.");
            var framesPath = capture.ResolveReport(id, "frames.csv");
            var frameCsv = File.ReadAllText(framesPath);
            Check(File.ReadLines(framesPath).Count() == 1001 && frameCsv.Contains("\"'=Fixture, Test.exe\"") && !frameCsv.Contains("0xCAFE"), "Per-frame CSV retains raw samples and sanitizes process names and swap-chain addresses.");
            var html = File.ReadAllText(capture.ResolveReport(id, "html"));
            Check(html.Contains("Fixture &lt;Board&gt;") && html.Contains("=&lt;Fixture&gt;&amp;") && html.Contains("59 / 60") && html.Contains("120"), "HTML escapes text and shows coverage and sample extrema");
            Throws<ArgumentException>(() => capture.ResolveReport("../invalid", "html"), "Traversal must be rejected.");
            Check(html.Contains("<td>25</td>") && html.Contains("1000 / 1000"), "Frame report computes low percentiles from the same raw frame intervals.");
            var history = capture.WindowHistory();
            Check(history.Series.Single().Samples.Any(sample => sample.Value == 120), "Recording history preserves peaks.");
            capture.Export(id, "csv");
            await Settled(capture);
            Check(csv == File.ReadAllText(capture.ResolveReport(id, "csv")), "A repeated export emits identical CSV.");

            var longCapture = capture.Start(60, null);
            for (var second = 0; second < 3600; second++)
            {
                var now = clock.GetUtcNow().ToUnixTimeMilliseconds();
                capture.Append(now, [new Reading("cpu_usage", device.Id, second == 2200 ? 99.12345678901234 : 0, "%", "Fixture", now, "read")], [device]);
                clock.Advance(TimeSpan.FromSeconds(1));
            }
            capture.Tick();
            await Settled(capture);
            var longSeries = capture.WindowHistory().Series.Single().Samples;
            Check(longSeries.Count < 2200 && longSeries.Any(sample => sample.Value == 99.12345678901234), "A 60-minute history is bounded and preserves the original peak.");
            Check(File.ReadLines(capture.ResolveReport(longCapture.Id!, "csv")).Count() == 3601, "A long CSV preserves every original sample.");

            var interrupted = capture.Start(5, "Fixture");
            var startedAt = clock.GetUtcNow().ToUnixTimeMilliseconds();
            capture.Append(startedAt, [new Reading("cpu_usage", device.Id, 33, "%", "Fixture", startedAt, "read")], [device]);
            capture.Dispose();
            using var recovered = new CaptureSession(directory, clock);
            Check(recovered.State().State == "interrupted" && recovered.State().SampleCount == 1, "Restart retains interrupted data.");
            recovered.Export(interrupted.Id!, null);
            await Settled(recovered);
            Check(recovered.State().Formats.Contains("csv"), "Interrupted data is exportable.");
            var stopped = recovered.Start(15, null);
            var nowStopped = clock.GetUtcNow().ToUnixTimeMilliseconds();
            recovered.Append(nowStopped, [new Reading("cpu_usage", device.Id, 5, "%", "Fixture", nowStopped, "read")], [device]);
            Directory.CreateDirectory(Path.Combine(directory, $"monitor-{stopped.Id}.html"));
            recovered.Stop();
            await Settled(recovered);
            Check(recovered.State().State == "export_failed" && recovered.State().SampleCount == 1, "Output failure keeps recorded samples.");
            Directory.Delete(Path.Combine(directory, $"monitor-{stopped.Id}.html"));
            recovered.Export(stopped.Id!, null);
            await Settled(recovered);
            Check(recovered.State().State == "stopped" && recovered.State().Formats.Contains("html"), "Early stop and export retry retain the original terminal state.");
        }
        finally
        {
            if (Directory.Exists(directory)) Directory.Delete(directory, recursive: true);
        }
        Console.WriteLine("Capture timing, report fidelity, recovery and export retry passed.");
    }

    private static void CheckFps()
    {
        var header = PresentMonCsv.ParseHeader("Application,ProcessID,SwapChainAddress,CPUStartQPC,FrameTime,DisplayedTime,FrameType,AnimationError,GPUBusy,DisplayLatency");
        var row = header!.ParseFrame("\"Game, Test.exe\",17,0xCAFE,1050000,12.5,16.5,Application,NA,27.5,31.75", 17, 1_050_000, 4000, 1000);
        Check(row is { FrameTimeMs: 16.5, GpuBusyMs: 27.5, DisplayLatencyMs: 31.75, AnimationErrorMs: null, TargetName: "Game, Test.exe" }, "CSV supports quoting, NA and optional frame values.");
        Check(header.ParseFrame("Game.exe,18,0xCAFE,1050000,12.5,16.5,Application,0,0,0", 17, 1_050_000, 4000, 1000) is null, "Rows from the old target are discarded.");
        Check(PresentMonCsv.ParseHeader("Application,ProcessID") is null, "Missing required CSV columns prevent acquisition.");
        var frames = Enumerable.Range(0, 1000).Select(index => row! with { FrameTimeMs = index == 999 ? 40 : 10 }).ToArray();
        var result = PresentMonTracker.Summarize(frames);
        Check(Math.Abs(result.Fps!.Value - 1000000d / 10030) < 0.000001 && result.Low1Pct == 10000d / 130 && result.Low01Pct == 25, "FPS and lows use reciprocal mean intervals.");
        Check(PresentMonTracker.Summarize(frames.Take(99).ToArray()).Low1Pct is null, "1% low waits for 100 intervals.");
        Check(PresentMonTracker.Summarize(frames.Take(999).ToArray()).Low01Pct is null, "0.1% low waits for 1,000 intervals.");
        using var tracker = new PresentMonTracker(Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString("N"), "PresentMon.exe"));
        Check(tracker.State().Status == "disabled" && tracker.Configure(true, "foreground", null).Status == "unavailable", "Missing optional plugin is explicit and disabled by default.");
        Console.WriteLine("PresentMon CSV, nulls, process isolation, FPS and low-percentile calculations passed.");
    }

    private static async Task Settled(CaptureSession capture)
    {
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        while (capture.State().State == "writing")
        {
            await Task.Delay(50, timeout.Token);
            capture.Tick();
        }
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }

    private static void Throws<T>(Action action, string message) where T : Exception
    {
        try { action(); }
        catch (T) { return; }
        throw new InvalidOperationException(message);
    }

    private sealed class TestClock : TimeProvider
    {
        private long milliseconds;
        public override DateTimeOffset GetUtcNow() => DateTimeOffset.UnixEpoch.AddMilliseconds(milliseconds);
        public override long GetTimestamp() => milliseconds;
        public override long TimestampFrequency => 1000;
        public void Advance(TimeSpan duration) => milliseconds += (long)duration.TotalMilliseconds;
    }
}
