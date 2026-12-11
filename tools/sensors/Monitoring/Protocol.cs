using System.Text;
using System.Text.Json;

namespace Adlink.Sensors.Monitoring;

public sealed record Reading(string MetricId, string DeviceId, double? Value, string Unit, string Source, long? SampledAtMs, string Status);
public sealed record MonitorDevice(string Id, string Kind, string Name)
{
    internal string? AdapterLuid { get; init; }
}
public sealed record TimeWindow(long StartMs, long EndMs);
public sealed record MetricSeries(string MetricId, string DeviceId, IReadOnlyList<Reading> Samples);

public static class Protocol
{
    public static JsonSerializerOptions Json { get; } = new() { PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower };

    internal static async Task<int> RunAsync()
    {
        using var input = new StreamReader(Console.OpenStandardInput(), new UTF8Encoding(false));
        await using var output = new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false)) { AutoFlush = true };
        // Some sources write their diagnostics through Console rather than using a logging provider.
        Console.SetOut(Console.Error);
        using var session = new MonitorSession();
        await output.WriteLineAsync(JsonSerializer.Serialize(new
        {
            version = 1, ready = true, sources = session.Sources,
        }, Json));
        while (await input.ReadLineAsync() is { } line)
        {
            JsonElement? id = null;
            object? data = null;
            ProtocolError? error = null;
            var shutdown = false;
            try
            {
                if (line.Length > 65_536) throw new ArgumentException("Request exceeds the maximum length.");
                using var document = JsonDocument.Parse(line);
                var request = document.RootElement;
                if (request.ValueKind != JsonValueKind.Object) throw new ArgumentException("A request object is required.");
                if (request.TryGetProperty("id", out var requestId) && requestId.ValueKind is JsonValueKind.String or JsonValueKind.Number)
                    id = requestId.Clone();
                if (id is null) throw new ArgumentException("A string or numeric request ID is required.");
                if (!request.TryGetProperty("version", out var version) || version.ValueKind != JsonValueKind.Number ||
                    !version.TryGetInt32(out var protocolVersion) || protocolVersion != 1)
                {
                    error = new("unsupported_version", "Protocol version 1 is required.");
                }
                else
                {
                    var action = RequiredString(request, "action");
                    if (!request.TryGetProperty("args", out var arguments) || arguments.ValueKind != JsonValueKind.Object)
                        throw new ArgumentException("An args object is required.");
                    data = await session.Execute(action, arguments);
                    shutdown = action == "shutdown";
                }
            }
            catch (JsonException) { error = new("invalid_request", "Invalid request JSON."); }
            catch (ArgumentException exception) { error = new("invalid_request", exception.Message); }
            catch (NotSupportedException exception) { error = new("unknown_action", exception.Message); }
            catch (UnauthorizedAccessException exception) { error = new("denied", exception.Message); }
            catch (FileNotFoundException exception) { error = new("not_found", exception.Message); }
            catch (InvalidOperationException exception) { error = new("invalid_state", exception.Message); }
            catch (Exception exception)
            {
                Console.Error.WriteLine(exception);
                error = new("failed", "The monitor could not complete the request.");
            }
            await output.WriteLineAsync(JsonSerializer.Serialize(new { version = 1, id, ok = error is null, data, error }, Json));
            if (shutdown) break;
        }
        return 0;
    }

    internal static string RequiredString(JsonElement args, string name) =>
        OptionalString(args, name) ?? throw new ArgumentException($"{name} is required.");

    internal static string? OptionalString(JsonElement args, string name)
    {
        if (!args.TryGetProperty(name, out var value) || value.ValueKind == JsonValueKind.Null) return null;
        if (value.ValueKind != JsonValueKind.String || string.IsNullOrWhiteSpace(value.GetString()))
            throw new ArgumentException($"{name} must be a nonempty string.");
        return value.GetString();
    }

    internal static int? OptionalInt(JsonElement args, string name)
    {
        if (!args.TryGetProperty(name, out var value) || value.ValueKind == JsonValueKind.Null) return null;
        if (value.ValueKind != JsonValueKind.Number || !value.TryGetInt32(out var number))
            throw new ArgumentException($"{name} must be an integer.");
        return number;
    }

    internal static bool? OptionalBool(JsonElement args, string name)
    {
        if (!args.TryGetProperty(name, out var value) || value.ValueKind == JsonValueKind.Null) return null;
        if (value.ValueKind is not (JsonValueKind.True or JsonValueKind.False))
            throw new ArgumentException($"{name} must be a boolean.");
        return value.GetBoolean();
    }

    private sealed record ProtocolError(string Code, string Message);
}
