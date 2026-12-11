using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text.Json;

namespace Adlink.Stress;

internal static class StressPlugin
{
    internal static (string? Path, WorkloadCapability Capability) Locate(string toolsRoot, string id, string entrypoint, string reasonPrefix)
    {
        if (!OperatingSystem.IsWindows() || RuntimeInformation.ProcessArchitecture != Architecture.X64)
            return Unavailable("platform_unavailable");
        try
        {
            using var document = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(toolsRoot, "manifest.json")));
            if (document.RootElement.GetProperty("version").GetInt32() != 1) return Unavailable("manifest_invalid");
            var component = document.RootElement.GetProperty("components").EnumerateArray()
                .SingleOrDefault(item => item.GetProperty("id").GetString() == id);
            if (component.ValueKind == JsonValueKind.Undefined) return Unavailable("missing");
            var artifact = component.GetProperty("artifacts").EnumerateArray().SingleOrDefault(item =>
                item.GetProperty("rid").GetString() == "win-x64" && item.GetProperty("package_targets").EnumerateArray()
                    .Any(target => target.GetString() == "win-x64"));
            if (artifact.ValueKind == JsonValueKind.Undefined) return Unavailable("platform_unavailable");
            if (artifact.GetProperty("entrypoint").GetString() != entrypoint) return Unavailable("manifest_invalid");
            var file = artifact.GetProperty("files").EnumerateArray().Single(item => item.GetProperty("path").GetString() == entrypoint);
            var path = Path.Combine(toolsRoot, entrypoint);
            using var input = File.OpenRead(path);
            if (!string.Equals(Convert.ToHexString(SHA256.HashData(input)), file.GetProperty("sha256").GetString(), StringComparison.OrdinalIgnoreCase))
                return Unavailable("hash_mismatch");
            return (path, new(true, Version: artifact.GetProperty("version").GetString()));
        }
        catch (FileNotFoundException) { return Unavailable("missing"); }
        catch (DirectoryNotFoundException) { return Unavailable("missing"); }
        catch (UnauthorizedAccessException) { return Unavailable("denied"); }
        catch (Exception error) when (error is IOException or JsonException or KeyNotFoundException or InvalidOperationException or FormatException)
        {
            return Unavailable("manifest_invalid");
        }

        (string?, WorkloadCapability) Unavailable(string reason) => (null, new(false, $"{reasonPrefix}_{reason}"));
    }
}
