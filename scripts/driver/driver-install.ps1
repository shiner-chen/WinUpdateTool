#Requires -Version 5.1
[CmdletBinding(DefaultParameterSetName='Import')]
param(
    [Parameter(Mandatory=$true, ParameterSetName='Import')]
    [Parameter(ParameterSetName='Packages')]
    [string]$Source = (Join-Path $env:LOCALAPPDATA 'ADLINK Maintenance Tool\Drivers'),
    [Parameter(Mandatory=$true, ParameterSetName='Packages')]
    [switch]$Packages
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\common\admin-check.ps1')
. (Join-Path $PSScriptRoot '..\common\json-output.ps1')
. (Join-Path $PSScriptRoot '..\common\logger.ps1')
$logFile = Get-MaintenanceLogPath 'driver-install.log'
. (Join-Path $PSScriptRoot 'driver-package-install.ps1')
$pendingName = '.WinUpdateTool.DriverBackup.pending'

try {
    if (-not (Test-IsAdmin)) {
        throw [UnauthorizedAccessException]::new('请以管理员身份启动维护工具，再导入或安装驱动。')
    }
    if ($Source -notmatch '^[a-zA-Z]:[\\/]') { throw '请输入 Windows 本地驱动目录的绝对路径。' }
    try {
        $root = Get-Item -LiteralPath $Source
    } catch [System.Management.Automation.ItemNotFoundException], [System.Management.Automation.DriveNotFoundException] {
        Write-JsonError -ErrorCode 'DRIVER_SOURCE_EMPTY' -Message "驱动目录不存在。$Source"
        exit 1
    }
    if ($root -isnot [IO.DirectoryInfo]) { throw "驱动路径不是目录。$Source" }
    $drive = [IO.DriveInfo]::new($root.Root.FullName)
    if ($drive.DriveType -notin 'Fixed','Removable') { throw '请选择本地磁盘上的驱动目录。' }
    for ($parent = $root; $null -ne $parent; $parent = $parent.Parent) {
        if ($parent.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
            throw '请选择一个不经过符号链接的驱动目录。'
        }
        if (Test-Path -LiteralPath (Join-Path $parent.FullName $pendingName)) {
            throw '该驱动备份尚未完成。请选择完整的备份目录。'
        }
    }

    if ($Packages) {
        $logFile = Get-MaintenanceLogPath 'driver-package-install.log'
        Install-OfflineDriverPackages -Root $root
        return
    }

    $folders = [Collections.Generic.Stack[IO.DirectoryInfo]]::new()
    $folders.Push($root)
    $files = @(
        while ($folders.Count -gt 0) {
            $folder = $folders.Pop()
            if (Test-Path -LiteralPath (Join-Path $folder.FullName $pendingName)) {
                throw "发现未完成的驱动备份：$($folder.FullName)"
            }
            foreach ($item in (Get-ChildItem -LiteralPath $folder.FullName)) {
                if ($item.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) { continue }
                if ($item -is [IO.DirectoryInfo]) { $folders.Push($item) }
                elseif ($item.Extension -eq '.inf') { $item }
            }
        }
    )
    if (-not $files.Count) {
        Write-JsonError -ErrorCode 'DRIVER_SOURCE_EMPTY' -Message '目录中没有可导入的 INF 驱动文件。'
        exit 1
    }

    $reboot = $false
    $failed = 0
    $processed = 0
    $results = @(
        foreach ($file in ($files | Sort-Object FullName)) {
            $processed++
            Write-Log -LogFile $logFile -Level INFO -Message "正在处理 $processed/$($files.Count)。$($file.Name)"
            $result = Install-DriverInfFile -File $file
            if ($result.status -eq 'failed') { $failed++ }
            if ($result.exit_code -eq 3010) { $reboot = $true }
            $result
        }
    )
    $data = @{ drivers = $results; reboot_required = $reboot }
    if ($failed -gt 0) {
        Write-JsonError -ErrorCode 'DRIVER_INSTALL_INCOMPLETE' -Message "$failed 个驱动包未完成。请查看安装日志。" -Data $data
        exit 1
    }
    Write-JsonOutput -Success $true -Message "已处理 $processed 个驱动包。Windows 会为匹配设备选用合适的驱动。" -Data $data
} catch {
    $code = if ($_.Exception -is [UnauthorizedAccessException]) { 'PERMISSION_DENIED' } else { 'DRIVER_INSTALL_FAILED' }
    Write-JsonError -Message $_.Exception.Message -ErrorCode $code
    exit 1
}
