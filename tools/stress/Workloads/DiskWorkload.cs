using System.Diagnostics;
using System.Security.Cryptography;

namespace Adlink.Stress;

internal sealed class DiskWorkload(string directory, Func<long> availableBytes, int blockBytes = 1024 * 1024) : IWorkload
{
    internal static DiskWorkload ForSystemVolume(string stateDirectory)
    {
        string systemVolume = Path.GetPathRoot(Environment.SystemDirectory)!;
        string localData = Path.GetFullPath(stateDirectory);
        string parent = string.Equals(Path.GetPathRoot(localData), systemVolume, StringComparison.OrdinalIgnoreCase)
            ? localData : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "ADLINK Maintenance Tool");
        return new(Path.Combine(parent, "Stress Disk"), () =>
            string.Equals(Path.GetPathRoot(parent), systemVolume, StringComparison.OrdinalIgnoreCase)
                ? new DriveInfo(systemVolume).AvailableFreeSpace - 2L * 1024 * 1024 * 1024 : 0);
    }

    public ValueTask<WorkloadCapability> ProbeAsync(PhaseRequest phase, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        try
        {
            CheckPath();
            if (availableBytes() < blockBytes) return ValueTask.FromResult(new WorkloadCapability(false, "disk_low_space"));
            Directory.CreateDirectory(directory);
            CheckPath();
            using var probe = new FileStream(Path.Combine(directory, $"{Guid.NewGuid():N}.tmp"), FileMode.CreateNew,
                FileAccess.Write, FileShare.None, 1, FileOptions.DeleteOnClose);
            return ValueTask.FromResult(new WorkloadCapability(true, Version: "1"));

        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        { return ValueTask.FromResult(new WorkloadCapability(false, "disk_path_unavailable")); }
    }

    public async Task RunAsync(PhaseExecution execution, Func<WorkloadEvent, ValueTask> emit, CancellationToken token)
    {
        CheckPath();
        Directory.CreateDirectory(directory);
        CheckPath();
        if (token.IsCancellationRequested) return;
        string path = Path.Combine(directory, $"{execution.PhaseId:N}.tmp");
        long budget = execution.WriteBudget ?? long.Parse(execution.Request.Configuration.DiskCapBytes);
        byte[] expected = new byte[blockBytes];
        byte[] readback = new byte[blockBytes];
        long written = 0, verified = 0, blocks = 0;
        double writeSeconds = 0, readSeconds = 0;
        string? limit = null;
        await using (var file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None,
            bufferSize: 1, FileOptions.Asynchronous | FileOptions.WriteThrough | FileOptions.DeleteOnClose))
        {
            await emit(new("device_ready", DeviceId: Path.GetPathRoot(path), Message: "write_through"));
            while (!token.IsCancellationRequested && Stopwatch.GetTimestamp() < execution.DeadlineTimestamp)
            {
                if (budget - written < blockBytes) { limit = "disk_write_cap"; break; }
                if (availableBytes() < blockBytes) { limit = "disk_low_space"; break; }
                long offset = blocks % 64 * blockBytes;
                // Charge the whole attempt even if the device fails during the write.
                written += blockBytes;
                RandomNumberGenerator.Fill(expected);
                file.Position = offset;
                long tick = Stopwatch.GetTimestamp();
                try
                {
                    await file.WriteAsync(expected, CancellationToken.None);
                    file.Flush(flushToDisk: true);
                    writeSeconds += Stopwatch.GetElapsedTime(tick).TotalSeconds;
                    file.Position = offset;
                    tick = Stopwatch.GetTimestamp();
                    await file.ReadExactlyAsync(readback, CancellationToken.None);
                    readSeconds += Stopwatch.GetElapsedTime(tick).TotalSeconds;
                    if (!expected.AsSpan().SequenceEqual(readback)) throw new InvalidDataException("disk_readback_mismatch");
                    verified += blockBytes;
                    blocks++;
                }
                catch (IOException error)
                {
                    await emit(new("error", blocks, Message: error.Message, BytesWritten: written, BytesVerified: verified));
                    return;
                }
                await emit(new("stats", blocks, BytesWritten: written, BytesVerified: verified,
                    WriteBytesPerSecond: writeSeconds > 0 ? verified / writeSeconds : null,
                    ReadBytesPerSecond: readSeconds > 0 ? verified / readSeconds : null));
            }
        }
        await emit(new("done", blocks, Message: limit, Outcome: limit is null ? null : "partial",
            BytesWritten: written, BytesVerified: verified,
            WriteBytesPerSecond: writeSeconds > 0 ? verified / writeSeconds : null,
            ReadBytesPerSecond: readSeconds > 0 ? verified / readSeconds : null));
    }

    private void CheckPath()
    {
        for (DirectoryInfo? folder = new(directory); folder is not null; folder = folder.Parent)
        {
            try
            {
                if ((File.GetAttributes(folder.FullName) & FileAttributes.ReparsePoint) != 0)
                    throw new IOException("disk_reparse_point");
            }
            catch (FileNotFoundException) { }
            catch (DirectoryNotFoundException) { }
        }
    }
}
