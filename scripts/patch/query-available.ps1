#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\common\json-output.ps1')
. (Join-Path $PSScriptRoot '..\common\logger.ps1')
. (Join-Path $PSScriptRoot 'patch-identity.ps1')
$logFile = Get-MaintenanceLogPath 'query-available-patches.log'
try {
    Write-Log -LogFile $logFile -Level INFO -Message '正在通过 Windows Update 查询可用系统更新。'
    $session = New-Object -ComObject Microsoft.Update.Session
    $found = $session.CreateUpdateSearcher().Search("IsInstalled=0 and IsHidden=0 and Type='Software'")
    if ($found.ResultCode -ne 2) { throw "Windows Update 搜索未完成（结果 $($found.ResultCode)）。" }
    $patches = @(foreach ($update in $found.Updates) { ConvertTo-PatchSummary $update })
    Write-JsonOutput -Success $true -Message "找到 $($patches.Count) 项可用更新。" -Data @{patches = $patches}
} catch { Write-PatchError $_ $logFile; exit 1 }
