#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$Destination,
    [switch]$Selected
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\common\admin-check.ps1')
. (Join-Path $PSScriptRoot '..\common\json-output.ps1')
. (Join-Path $PSScriptRoot '..\common\logger.ps1')
$logFile = Get-MaintenanceLogPath 'driver-export.log'

try {
    if (-not (Test-IsAdmin)) { throw [UnauthorizedAccessException]::new("请以管理员身份启动维护工具，再备份驱动。") }
    $packages = @('*')
    if ($Selected) {
        $packages = ConvertFrom-Json -InputObject ([Console]::In.ReadToEnd())
        if ($packages -isnot [array] -or $packages.Count -eq 0 -or @($packages | Where-Object {
            $_ -isnot [string] -or $_ -notmatch '\Aoem[0-9]{1,10}\.inf\z'
        }).Count -gt 0) {
            throw '请指定有效的第三方驱动 INF 名称。'
        }
        $packages = @($packages | Sort-Object -Unique)
    }
    if ($Destination -notmatch '^[a-zA-Z]:[\\/]') { throw '请输入 Windows 本地备份目录的绝对路径。' }
    $directory = [IO.DirectoryInfo]::new([IO.Path]::GetFullPath($Destination))
    $drive = [IO.DriveInfo]::new($directory.Root.FullName)
    if ($drive.DriveType -notin 'Fixed','Removable') { throw '请选择本地磁盘上的备份目录。' }
    for ($parent = $directory; $null -ne $parent; $parent = $parent.Parent) {
        if ($parent.Exists -and $parent.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
            throw '请选择一个不经过符号链接的备份目录。'
        }
    }

    $path = $directory.FullName
    $directory.Create()
    if (Get-ChildItem -LiteralPath $path -Force | Select-Object -First 1) {
        throw '备份目标必须是新目录或空目录。'
    }
    $pendingName = '.WinUpdateTool.DriverBackup.pending'
    $pending = Join-Path $path $pendingName
    $marker = Join-Path $path '.WinUpdateTool.DriverBackup'
    [IO.File]::Open($pending, [IO.FileMode]::CreateNew).Dispose()
    if (Get-ChildItem -LiteralPath $path -Force | Where-Object Name -ne $pendingName | Select-Object -First 1) {
        [IO.File]::Delete($pending)
        throw '备份目录已经包含其他文件。'
    }

    Write-Log -LogFile $logFile -Level INFO -Message "正在导出第三方驱动到 $path"
    $tool = Join-Path $env:SystemRoot 'System32\pnputil.exe'
    foreach ($package in $packages) {
        if ($Selected) {
            Write-Log -LogFile $logFile -Level INFO -Message "正在备份 $package"
        }
        & $tool /export-driver $package $path | ForEach-Object {
            if ($_) { Write-Log -LogFile $logFile -Level INFO -Message $_ }
        }
        if ($LASTEXITCODE -ne 0) {
            throw "PnPUtil 未能导出 $package（退出码 $LASTEXITCODE）。请查看日志和备份目录。"
        }
    }
    $count = @(Get-ChildItem -LiteralPath $path -File -Filter '*.inf' -Recurse).Count
    if ($count -eq 0) { throw 'Windows 未导出任何 INF 文件。' }
    [IO.File]::Move($pending,$marker)
    Write-JsonOutput -Success $true -Message "备份完成，导出 $count 个 INF 文件。" -Data @{ path = $path; inf_count = $count }
} catch {
    $code = if ($_.Exception -is [UnauthorizedAccessException]) { 'PERMISSION_DENIED' } else { 'DRIVER_BACKUP_FAILED' }
    Write-JsonError -Message $_.Exception.Message -ErrorCode $code
    exit 1
}
