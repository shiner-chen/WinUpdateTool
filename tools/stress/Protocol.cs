using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Adlink.Stress;

internal static class Protocol
{
    internal static JsonSerializerOptions Json { get; } = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow,
    };

    internal static async Task ServeAsync(RunController controller)
    {
        using var input = new StreamReader(Console.OpenStandardInput(), new UTF8Encoding(false));
        await using var output = new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false)) { AutoFlush = true };
        await output.WriteLineAsync(JsonSerializer.Serialize(new { version = 1, ready = true }, Json));
        while (await input.ReadLineAsync() is { } line)
        {
            JsonElement? id = null;
            object? data = null;
            object? error = null;
            bool shutdown = false;
            try
            {
                if (line.Length > 65_536) throw new StressException("invalid_request", "Request is too large.");
                using var document = JsonDocument.Parse(line);
                var request = document.RootElement;
                if (request.ValueKind != JsonValueKind.Object || !request.TryGetProperty("id", out var requestId) ||
                    requestId.ValueKind is not (JsonValueKind.String or JsonValueKind.Number))
                    throw new StressException("invalid_request", "A request ID is required.");
                id = requestId.Clone();
                if (!request.TryGetProperty("version", out var version) || version.ValueKind != JsonValueKind.Number ||
                    !version.TryGetInt32(out var protocolVersion) || protocolVersion != 1)
                    throw new StressException("unsupported_version", "Protocol version 1 is required.");
                if (!request.TryGetProperty("action", out var action) || action.ValueKind != JsonValueKind.String ||
                    !request.TryGetProperty("args", out var args) || args.ValueKind != JsonValueKind.Object)
                    throw new StressException("invalid_request", "An action and arguments object are required.");

                data = action.GetString() switch
                {
                    "capabilities" => await controller.CapabilitiesAsync(default),
                    "preview" => await controller.PreviewAsync(ReadConfig(args)),
                    "start" => await controller.StartAsync(RequiredId(args, "plan_id"), OptionalFlag(args, "accept_unavailable")),
                    "current" => controller.Current,
                    "history" => controller.History(),
                    "details" => controller.Details(RequiredId(args, "run_id")),
                    "report" => await controller.ReportAsync(RequiredId(args, "run_id"), ReadFormat(args)),
                    "export" => new { path = await controller.ExportAsync(RequiredId(args, "run_id"), ReadFormat(args)) },
                    "open-report-directory" => new { path = controller.OpenReportDirectory() },
                    "skip" => controller.Skip(RequiredId(args, "run_id"), RequiredId(args, "phase_id")),
                    "stop" => controller.Stop(RequiredId(args, "run_id"), OptionalFlag(args, "defer_auto_export")),
                    "shutdown" => null,
                    _ => throw new StressException("unknown_action", "Unknown stress action."),
                };
                shutdown = action.GetString() == "shutdown";
                if (shutdown) await controller.DisposeAsync();
            }
            catch (StressException failure) { error = new { code = failure.Code, message = failure.Message }; }
            catch (JsonException) { error = new { code = "invalid_request", message = "Invalid request JSON or field type." }; }
            catch (UnauthorizedAccessException) { error = new { code = "denied", message = "Access to the stress state or machine lock was denied." }; }
            catch (Exception failure)
            {
                Console.Error.WriteLine(failure);
                error = new { code = "failed", message = "The stress controller could not complete the request." };
            }
            await output.WriteLineAsync(JsonSerializer.Serialize(new { version = 1, id, ok = error is null, data, error }, Json));
            if (shutdown) break;
        }
    }

    private static StressConfig ReadConfig(JsonElement args) => args.Deserialize<StressConfig>(Json)
        ?? throw new StressException("invalid_config", "A stress configuration is required.");

    private static string ReadFormat(JsonElement args) => args.TryGetProperty("format", out var value) &&
        value.ValueKind == JsonValueKind.String && value.GetString() is "html" or "txt" or "json"
        ? value.GetString()! : throw new StressException("invalid_format", "Use HTML, TXT or JSON.");

    private static Guid RequiredId(JsonElement args, string key) => args.TryGetProperty(key, out var value) &&
        value.ValueKind == JsonValueKind.String && value.TryGetGuid(out var id) ? id
        : throw new StressException("invalid_request", $"{key} must be a UUID.");

    private static bool OptionalFlag(JsonElement args, string key) => args.TryGetProperty(key, out var value) && value.ValueKind switch
    {
        JsonValueKind.True => true,
        JsonValueKind.False => false,
        _ => throw new StressException("invalid_request", $"{key} must be a boolean."),
    };
}
