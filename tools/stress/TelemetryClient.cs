using System.Net.Http.Json;
using System.Text.Json;

namespace Adlink.Stress;

internal sealed class TelemetryClient(Uri address) : IDisposable
{
    private readonly HttpClient http = new(new HttpClientHandler { AllowAutoRedirect = false, UseProxy = false })
    { BaseAddress = address, Timeout = TimeSpan.FromSeconds(2) };

    internal static TelemetryClient? Create(string? url) => Uri.TryCreate(url, UriKind.Absolute, out var address) &&
        address.Scheme == "http" && address.Host == "127.0.0.1" && address.UserInfo.Length == 0 && address.PathAndQuery == "/"
        ? new(address) : null;

    internal async Task ObserveAsync(Guid runId, Action<TelemetryObservation> observe, CancellationToken token)
    {
        string consumer = $"stress-{runId:D}";
        bool? available = null;
        long? lastSnapshot = null;
        long renewAt = Environment.TickCount64;
        try
        {
            using var timer = new PeriodicTimer(TimeSpan.FromSeconds(1));
            do
            {
                try
                {
                    if (Environment.TickCount64 >= renewAt)
                    {
                        await LeaseAsync("consumer.renew", consumer, token);
                        renewAt = Environment.TickCount64 + 4000;
                    }
                    using var response = await http.GetFromJsonAsync<JsonDocument>("/api/v1/monitor/snapshot?window=live&history=false", token);
                    var sample = Observation(response!.RootElement);
                    if (sample.SampledAtMs is long stamp && stamp != lastSnapshot)
                    {
                        observe(sample);
                        lastSnapshot = stamp;
                    }
                    available = true;
                }
                catch (OperationCanceledException) when (token.IsCancellationRequested) { break; }
                catch (Exception error) when (error is HttpRequestException or OperationCanceledException or JsonException or KeyNotFoundException or InvalidOperationException)
                {
                    if (available != false) observe(new(null, [], "monitor_unavailable"));
                    available = false;
                    renewAt = Environment.TickCount64;
                }
            } while (await timer.WaitForNextTickAsync(token));
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        finally
        {
            try { await LeaseAsync("consumer.release", consumer, CancellationToken.None); }
            catch (Exception error) when (error is HttpRequestException or OperationCanceledException) { }
        }
    }

    private async Task LeaseAsync(string action, string consumer, CancellationToken token)
    {
        using var response = await http.PostAsJsonAsync("/api/v1/monitor/commands", new { action, args = new { consumer_id = consumer } }, token);
        response.EnsureSuccessStatusCode();
    }

    internal static TelemetryObservation Observation(JsonElement root)
    {
        if (!root.GetProperty("success").GetBoolean()) throw new InvalidOperationException("Monitoring request failed.");
        var data = root.GetProperty("data");
        var timestamp = data.GetProperty("sampled_at_ms");
        var readings = data.GetProperty("readings").EnumerateArray().Where(item => item.GetProperty("metric_id").GetString() is
            "cpu_usage" or "cpu_temperature" or "cpu_power" or "cpu_frequency" or "gpu_usage" or "gpu_temperature" or "gpu_power" or "disk_temperature")
            .Select(item => item.Clone()).ToArray();
        return new(timestamp.ValueKind == JsonValueKind.Number ? timestamp.GetInt64() : null, readings, null);
    }

    public void Dispose() => http.Dispose();
}

internal sealed record TelemetryObservation(long? SampledAtMs, JsonElement[] Readings, string? Reason);
