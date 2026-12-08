#Requires -Version 5.1

function Invoke-WindowsUpdateDownload {
    param(
        [Parameter(Mandatory=$true)] $Downloader,
        [Parameter(Mandatory=$true)] [scriptblock]$OnProgress
    )

    if (-not ('AdlinkMaintenance.DownloadCallbacks' -as [type])) {
        # WUA requires both COM callbacks even when the caller polls IDownloadJob.
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System.Runtime.InteropServices;

namespace AdlinkMaintenance
{
    [ComVisible(true)]
    [Guid("8c3f1cdd-6173-4591-aebd-a56a53ca77c1")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IDownloadProgressChangedCallback
    {
        void Invoke([MarshalAs(UnmanagedType.Interface)] object job, [MarshalAs(UnmanagedType.Interface)] object args);
    }

    [ComVisible(true)]
    [Guid("77254866-9f5b-4c8e-b9e2-c77a8530d64b")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IDownloadCompletedCallback
    {
        void Invoke([MarshalAs(UnmanagedType.Interface)] object job, [MarshalAs(UnmanagedType.Interface)] object args);
    }

    [ComVisible(true)]
    [ClassInterface(ClassInterfaceType.None)]
    public sealed class DownloadCallbacks : IDownloadProgressChangedCallback, IDownloadCompletedCallback
    {
        public void Invoke(object job, object args) { }
    }
}
'@
    }
    $callbacks = [AdlinkMaintenance.DownloadCallbacks]::new()
    $job = $Downloader.BeginDownload($callbacks, $callbacks, 0)
    try {
        $lastPercent = -1
        while (-not $job.IsCompleted) {
            # WUA may not expose a size until it resolves the applicable payloads.
            try { $progress = $job.GetProgress() }
            catch { $progress = $null }
            if ($null -ne $progress -and $progress.TotalBytesToDownload -gt 0) {
                $percent = [int]$progress.PercentComplete
                if ($percent -ge 0 -and $percent -le 100 -and $percent -ne $lastPercent) {
                    & $OnProgress $percent
                    $lastPercent = $percent
                }
            }
            if (-not $job.IsCompleted) { Start-Sleep -Seconds 1 }
        }
        return $Downloader.EndDownload($job)
    } finally {
        try {
            if (-not $job.IsCompleted) { $job.RequestAbort() }
        } finally {
            $job.CleanUp()
        }
    }
}
