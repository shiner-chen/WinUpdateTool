using Adlink.Stress;

if (args is ["opengl-worker", .. var workerArgs]) return OpenGlWorker.Run(workerArgs);

if (args is not ["serve"])
{
    Console.Error.WriteLine("Usage: adlink-stress serve");
    return 2;
}

string state = Environment.GetEnvironmentVariable("ADLINK_STRESS_STATE_DIR") ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ADLINK Maintenance Tool", "Stress");
string mutexName = OperatingSystem.IsWindows() ? @"Global\AdlinkMaintenanceTool.Stress" : "AdlinkMaintenanceTool.Stress";
var toolsRoot = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, ".."));
var engine = new CpuWorkload(toolsRoot);
var gpu = new GpuWorkload(toolsRoot);
var openGl = new OpenGlWorkload();
var workloads = new Dictionary<string, IWorkload>
{
    ["cpu"] = engine, ["cache"] = engine, ["ram"] = engine,
    ["gpu"] = new GpuRendererWorkload(openGl, gpu, TimeProvider.System, TimeSpan.FromSeconds(60)),
    ["vram"] = new VramWorkload(toolsRoot, gpu),
    ["power"] = new CombinedWorkload(engine, gpu, TimeProvider.System),
    ["transient"] = new TransientWorkload(engine, openGl, TimeProvider.System),
};
try
{
    if (OperatingSystem.IsWindows()) workloads["disk"] = DiskWorkload.ForSystemVolume(state);
    string reports = Environment.GetEnvironmentVariable("ADLINK_STRESS_REPORT_DIR") ?? Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "ADLINK Maintenance Tool", "Stress Reports");
    using var telemetry = TelemetryClient.Create(Environment.GetEnvironmentVariable("ADLINK_STRESS_MONITOR_URL"));
    await using var controller = new RunController(new RunStore(state), workloads, TimeProvider.System, mutexName, reports, telemetry,
        new HardwareEventCollector(Path.Combine(toolsRoot, "..", "scripts", "stress", "events.ps1")));
    await Protocol.ServeAsync(controller);
    return 0;
}
catch (Exception error)
{
    Console.Error.WriteLine(error.Message);
    return 1;
}
