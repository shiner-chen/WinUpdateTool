#Requires -Version 5.1
param(
    [Parameter(Mandatory=$true)] [string]$Selection,
    [string]$UpdateIds
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\common\json-output.ps1')
. (Join-Path $PSScriptRoot '..\common\logger.ps1')
. (Join-Path $PSScriptRoot '..\common\admin-check.ps1')
. (Join-Path $PSScriptRoot 'patch-identity.ps1')
. (Join-Path $PSScriptRoot 'download-progress.ps1')
$logFile = Get-MaintenanceLogPath 'online-patch.log'
try {
    Assert-Admin | Out-Null
    $selected = @(Get-PatchSelection $Selection)
    $specificUpdates = if ($UpdateIds) { $UpdateIds.Split(',') } else { @() }
    Write-Log -LogFile $logFile -Level INFO -Message '正在搜索可用更新。'
    $session = New-Object -ComObject Microsoft.Update.Session
    $search = $session.CreateUpdateSearcher().Search("IsInstalled=0 and IsHidden=0 and Type='Software'")
    if ($search.ResultCode -ne 2) { throw "Windows Update 搜索未完成（结果 $($search.ResultCode)）。" }
    $download = New-Object -ComObject Microsoft.Update.UpdateColl
    $matched = @{}
    $results = [Collections.Generic.List[object]]::new()
    foreach ($update in $search.Updates) {
        $ids = @($update.KBArticleIDs | ForEach-Object { "KB$_" })
        if ($specificUpdates) {
            $updateId = [string]$update.Identity.UpdateID
            if ($updateId -notin $specificUpdates) { continue }
            $matched[$updateId] = $true
        } else {
            if ($selected[0] -ne 'ALL' -and -not @($ids | Where-Object { $_ -in $selected }).Count) { continue }
            foreach ($id in $ids) { $matched[$id] = $true }
        }
        if ($update.InstallationBehavior.CanRequestUserInput) {
            $results.Add(@{ title = $update.Title; status = 'requires_interaction' })
            continue
        }
        if (-not $update.EulaAccepted) { $update.AcceptEula() }
        [void]$download.Add($update)
    }
    $requested = if ($specificUpdates) { $specificUpdates } else { $selected }
    foreach ($id in $requested) {
        if ($id -ne 'ALL' -and -not $matched.ContainsKey($id)) {
            $results.Add(@{ title = $id; status = 'unavailable' })
        }
    }
    $reboot = $false
    if ($download.Count -gt 0) {
        Write-Log -LogFile $logFile -Level INFO -Message "正在下载 $($download.Count) 项更新。"
        $downloader = $session.CreateUpdateDownloader()
        $downloader.Updates = $download
        Write-Host '补丁下载进度 开始'
        try {
            $downloadResult = Invoke-WindowsUpdateDownload -Downloader $downloader -OnProgress {
                param($percent)
                Write-Host "补丁下载进度 $percent%"
            }
        } finally {
            Write-Host '补丁下载进度 结束'
        }
        $install = New-Object -ComObject Microsoft.Update.UpdateColl
        for ($index = 0; $index -lt $download.Count; $index++) {
            $update = $download.Item($index)
            if ($update.IsDownloaded) { [void]$install.Add($update) }
            else {
                $code = $downloadResult.GetUpdateResult($index).HResult
                $results.Add(@{ title = $update.Title; status = 'download_failed'; code = ('0x{0:X8}' -f $code) })
                Write-Log -LogFile $logFile -Level WARN -Message "下载失败。$($update.Title)"
            }
        }
        if ($install.Count -gt 0) {
            Write-Log -LogFile $logFile -Level INFO -Message "正在安装 $($install.Count) 项更新。"
            $installer = $session.CreateUpdateInstaller()
            $installer.Updates = $install
            $installer.AllowSourcePrompts = $false
            if ($installer.RebootRequiredBeforeInstallation) {
                $reboot = $true
                foreach ($update in $install) { $results.Add(@{ title = $update.Title; status = 'reboot_before_install' }) }
            } else {
                $installation = $installer.Install()
                $reboot = $installation.RebootRequired
                for ($index = 0; $index -lt $install.Count; $index++) {
                    $outcome = $installation.GetUpdateResult($index)
                    $status = if ($outcome.ResultCode -eq 2) { 'installed' } else { 'failed' }
                    $level = if ($status -eq 'installed') { 'OK' } else { 'WARN' }
                    $title = ($install.Item($index)).Title
                    $results.Add(@{ title = $title; status = $status; code = ('0x{0:X8}' -f $outcome.HResult) })
                    Write-Log -LogFile $logFile -Level $level -Message "$title（$status）"
                }
            }
        }
    }
    Write-PatchInstallResult -Results $results.ToArray() -RebootRequired $reboot
} catch { Write-PatchError $_ $logFile; exit 1 }
