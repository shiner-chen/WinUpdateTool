using System.Runtime.InteropServices;

namespace Adlink.Stress;

// The same thread holds the mutex and the Windows execution state for the entire run.
internal sealed class RunLease : IDisposable
{
    private readonly ManualResetEventSlim release = new();
    private readonly Thread worker;
    private readonly TaskCompletionSource<bool> acquired = new(TaskCreationOptions.RunContinuationsAsynchronously);

    private RunLease(string name, bool keepAwake)
    {
        worker = new Thread(() => Hold(name, keepAwake)) { IsBackground = true, Name = "ADLINK stress run lock" };
        worker.Start();
    }

    internal static RunLease? TryAcquire(string name, bool keepAwake = false)
    {
        var lease = new RunLease(name, keepAwake);
        try
        {
            if (lease.acquired.Task.GetAwaiter().GetResult()) return lease;
            lease.Dispose();
            return null;
        }
        catch
        {
            lease.Dispose();
            throw;
        }
    }

    private void Hold(string name, bool keepAwake)
    {
        try
        {
            using var mutex = new Mutex(false, name);
            bool owns;
            try { owns = mutex.WaitOne(0); }
            catch (AbandonedMutexException) { owns = true; }
            if (!owns)
            {
                acquired.SetResult(false);
                return;
            }

            const uint continuous = 0x80000000;
            const uint systemRequired = 0x00000001;
            bool windowsWake = keepAwake && OperatingSystem.IsWindows();
            try
            {
                if (windowsWake && SetThreadExecutionState(continuous | systemRequired) == 0)
                    Console.Error.WriteLine("Unable to prevent sleep during the stress run.");
                acquired.SetResult(true);
                release.Wait();
            }
            finally
            {
                if (windowsWake) SetThreadExecutionState(continuous);
                mutex.ReleaseMutex();
            }
        }
        catch (Exception error) { acquired.TrySetException(error); }
    }

    public void Dispose()
    {
        release.Set();
        worker.Join();
        release.Dispose();
    }

    [DllImport("kernel32.dll")]
    private static extern uint SetThreadExecutionState(uint flags);
}
