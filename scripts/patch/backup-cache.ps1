#Requires -Version 5.1
param([Parameter(Mandatory=$true)][string]$Directory)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\common\admin-check.ps1')
. (Join-Path $PSScriptRoot '..\common\json-output.ps1')
. (Join-Path $PSScriptRoot '..\common\logger.ps1')
. (Join-Path $PSScriptRoot 'patch-identity.ps1')
$logFile = Get-MaintenanceLogPath 'backup-patches.log'

try {
    if (-not (Test-IsAdmin)) { throw [UnauthorizedAccessException]::new('请以管理员身份启动维护工具。') }
    if ($Directory -notmatch '^[a-zA-Z]:[\\/]') { throw '请输入本地补丁目录的绝对路径。' }
    $target = [IO.DirectoryInfo]::new([IO.Path]::GetFullPath($Directory))
    $drive = [IO.DriveInfo]::new($target.Root.FullName)
    if ($drive.DriveType -notin 'Fixed','Removable') { throw '请选择本地磁盘上的补丁目录。' }
    for ($parent = $target; $null -ne $parent; $parent = $parent.Parent) {
        if ($parent.Exists -and $parent.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
            throw '请选择不经过符号链接的补丁目录。'
        }
    }
    $session = New-Object -ComObject Microsoft.Update.Session
    $searcher = $session.CreateUpdateSearcher()
    $searcher.Online = $false
    $results = $searcher.Search("(IsHidden=0 and Type='Software' and IsInstalled=0) or (IsHidden=0 and Type='Software' and IsInstalled=1)")
    if ($results.ResultCode -ne 2) { throw "Windows Update 缓存查询未完成（结果 $($results.ResultCode)）。" }

    $cached = @($results.Updates | Where-Object IsDownloaded)
    if (-not $cached.Count) {
        Write-JsonOutput -Success $true -Message 'Windows Update 暂无已下载且可读取的补丁缓存。' -Data @{ exported = 0 }
        return
    }
    $folder = [IO.Directory]::CreateDirectory((Join-Path $target.FullName ('WindowsUpdateBackup-' + [guid]::NewGuid().ToString('N').Substring(0, 16))))
    $index = 0
    $exports = @(
        foreach ($update in $cached) {
            $index++
            $name = "update-$index"
            $directoryInfo = $folder.CreateSubdirectory($name)
            $package = $directoryInfo.FullName
            try {
                $update.CopyFromCache($package, $false)
                $fileCount = Get-PatchCacheFileCount $package
                if ($fileCount -eq 0) { throw [IO.IOException]::new('Windows Update 缓存未提供可导出的文件。', 0x80246007) }
                Write-Log -LogFile $logFile -Level OK -Message "$($update.Title) 已导出。"
                @{ title = $update.Title; status = 'exported'; files = $fileCount; path = $package }
            } catch {
                $detail = $_.Exception.Message
                $status = 'failed'
                if ($_.Exception.GetBaseException().HResult -eq 0x80246007) {
                    $detail = 'Windows Update 无法提供完整缓存文件（0x80246007）。'
                    $status = 'cache_unavailable'
                }
                # Delete only an empty directory. Preserve any files WUA managed to copy.
                try {
                    [IO.Directory]::Delete(('\\?\' + $package))
                    $package = $null
                } catch {
                    Write-Verbose $_.Exception.Message
                }
                Write-Log -LogFile $logFile -Level WARN -Message "$($update.Title) 无法完整导出。$detail"
                @{ title = $update.Title; status = $status; message = $detail; path = $package }
            }
        }
    )
    $exported = @($exports | Where-Object { $_.status -eq 'exported' }).Count
    $data = @{ path = $folder.FullName; exported = $exported; patches = $exports }
    if (-not @(Get-ChildItem -LiteralPath $folder.FullName -Force).Count) {
        try { $folder.Delete(); $data.path = $null } catch { Write-Verbose $_.Exception.Message }
    }
    if ($exported -eq 0 -and -not @($exports | Where-Object status -ne 'cache_unavailable').Count) {
        Write-JsonError -ErrorCode 'PATCH_CACHE_UNAVAILABLE' -Message 'Windows Update 没有提供可备份的完整缓存文件。' -Data $data
        exit 1
    }
    if ($exported -lt $cached.Count) {
        Write-JsonError -ErrorCode 'PATCH_BACKUP_INCOMPLETE' -Message "已导出 $exported/$($cached.Count) 项缓存。部分补丁未能备份。" -Data $data
        exit 1
    }
    Write-JsonOutput -Success $true -Message "已导出 $exported 项补丁缓存。备份目录：$($folder.FullName)" -Data $data
} catch {
    $code = if ($_.Exception -is [UnauthorizedAccessException]) { 'PERMISSION_DENIED' } else { 'PATCH_BACKUP_FAILED' }
    Write-JsonError -ErrorCode $code -Message $_.Exception.Message
    exit 1
}
