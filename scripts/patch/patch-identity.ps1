#Requires -Version 5.1

function Get-PatchSelection {
    param([AllowEmptyString()][string]$Selection)
    $items = @($Selection.Split(',') | ForEach-Object { $_.Trim().ToUpperInvariant() } | Select-Object -Unique)
    if ($items.Count -eq 1 -and $items[0] -eq 'ALL') { return 'ALL' }
    if ($items.Count -eq 0 -or @($items | Where-Object { $_ -notmatch '^KB[0-9]{5,10}$' }).Count) {
        throw '请选择补丁，或提供有效的 KB 编号。'
    }
    $items
}

function Get-OfflinePatchResult {
    param([long]$ExitCode)
    $code = '{0:X8}' -f ($ExitCode -band 4294967295L)
    $status = switch ($code) {
        { $_ -in '00000000','00000BC2','00000669','00240005' } { 'installed' }
        '00240006' { 'already_installed' }
        { $_ -in '80240017','800F081E' } { 'not_applicable' }
        '80242014' { 'pending_reboot' }
        default { 'failed' }
    }
    @{ status = $status; code = "0x$code"; reboot_required = $code -in '00000BC2','00000669','00240005','80242014' }
}

function ConvertTo-PatchSummary {
    param($Update)
    @{
        update_id = [string]$Update.Identity.UpdateID
        kb_id = (@($Update.KBArticleIDs | ForEach-Object { "KB$_" }) -join ', ')
        title = [string]$Update.Title
        size_mb = [Math]::Round($Update.MaxDownloadSize / 1MB, 1)
        severity = [string]$Update.MsrcSeverity
        installed = [bool]$Update.IsInstalled
    }
}

function Write-PatchInstallResult {
    param([object[]]$Results, [bool]$RebootRequired)
    $unfinished = @($Results | Where-Object { $_.status -notin 'installed','already_installed','not_applicable' }).Count
    $data = @{ patches = @($Results); reboot_required = $RebootRequired }
    if ($unfinished -gt 0) {
        Write-JsonError -ErrorCode 'PATCH_INSTALL_INCOMPLETE' -Message "$unfinished 项补丁未完成，请查看安装日志。" -Data $data
    } else {
        Write-JsonOutput -Success $true -Message "已处理 $($Results.Count) 项补丁。" -Data $data
    }
}

function Write-PatchError {
    param([System.Management.Automation.ErrorRecord]$ErrorRecord, [string]$LogFile)
    $code = if ($ErrorRecord.Exception -is [UnauthorizedAccessException]) { 'PERMISSION_DENIED' } else { 'PATCH_OPERATION_FAILED' }
    Write-Log -LogFile $LogFile -Level ERROR -Message $ErrorRecord.Exception.Message
    Write-JsonError -Message $ErrorRecord.Exception.Message -ErrorCode $code
}

function Get-PatchCacheFileCount {
    param([string]$Directory)

    # Windows PowerShell 5.1's provider can fail when a payload path exceeds MAX_PATH.
    $extended = '\\?\' + [IO.Path]::GetFullPath($Directory)
    return @([IO.Directory]::EnumerateFiles($extended, '*', [IO.SearchOption]::AllDirectories)).Count
}
