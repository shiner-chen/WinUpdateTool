using System.Diagnostics;

namespace Adlink.Stress;

internal sealed class WorkerInput(Process process) : IDisposable
{
    private readonly SemaphoreSlim writer = new(1);
    private bool stopping;

    internal async Task SendAsync(string command)
    {
        await writer.WaitAsync();
        try
        {
            if (stopping || process.HasExited) return;
            stopping = command == "stop";
            await process.StandardInput.WriteLineAsync(command);
            await process.StandardInput.FlushAsync();
        }
        finally { writer.Release(); }
    }

    public void Dispose() => writer.Dispose();
}
