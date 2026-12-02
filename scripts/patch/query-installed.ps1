#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\common\json-output.ps1')
. (Join-Path $PSScriptRoot '..\common\logger.ps1')
. (Join-Path $PSScriptRoot 'patch-identity.ps1')
$logFile = Get-MaintenanceLogPath 'query-installed-patches.log'
try {
    $patches = @(
        foreach ($update in (Get-HotFix | Sort-Object InstalledOn -Descending)) {
            $date = if ($update.InstalledOn -is [datetime]) { $update.InstalledOn.ToString('yyyy-MM-dd') } else { $null }
            @{ kb_id = [string]$update.HotFixID; title = [string]$update.Description; install_date = $date; installed = $true }
        }
    )
    Write-JsonOutput -Success $true -Message "找到 $($patches.Count) 项已安装的系统修补程序。" -Data @{patches = $patches}
} catch { Write-PatchError $_ $logFile; exit 1 }
