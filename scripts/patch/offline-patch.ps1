#Requires -Version 5.1
param(
    [Parameter(Mandatory=$true)] [string]$Directory,
    [string]$Selection = 'all'
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\common\json-output.ps1')
. (Join-Path $PSScriptRoot '..\common\logger.ps1')
. (Join-Path $PSScriptRoot '..\common\admin-check.ps1')
. (Join-Path $PSScriptRoot 'patch-identity.ps1')
$logFile = Get-MaintenanceLogPath 'offline-patch.log'
try {
    Assert-Admin | Out-Null
    $ids = @(Get-PatchSelection $Selection)
    if ($Directory -notmatch '^[a-zA-Z]:[\\/]') { throw '请输入 Windows 本地补丁目录的绝对路径。' }
    $root = Get-Item -LiteralPath $Directory
    if ($root -isnot [IO.DirectoryInfo]) { throw '请选择包含 MSU 或 CAB 文件的目录。' }
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($root.FullName))
    if ($drive.DriveType -eq 'Network') { throw '请将离线补丁复制到本机的普通目录。' }
    for ($parent = $root; $null -ne $parent; $parent = $parent.Parent) {
        if ($parent.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
            throw '请将离线补丁复制到本机的普通目录。'
        }
    }
    $files = @(Get-ChildItem -LiteralPath $root.FullName -File | Where-Object {
        $_.Extension -in '.msu','.cab' -and -not $_.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)
    })
    if (-not $files.Count) { throw '目录中没有 MSU 或 CAB 补丁文件。' }
    $architecture = (Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -Name PROCESSOR_ARCHITECTURE).ToLowerInvariant()
    $build = [int](Get-ItemPropertyValue -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name CurrentBuildNumber)
    $results = [Collections.Generic.List[object]]::new()
    $packages = @(
        foreach ($file in $files) {
            $nameIds = @([regex]::Matches($file.BaseName, '(?i)(?<![A-Z0-9])KB\d{5,10}(?![A-Z0-9])') | ForEach-Object { $_.Value.ToUpperInvariant() })
            if ($ids[0] -ne 'ALL' -and -not @($nameIds | Where-Object { $_ -in $ids }).Count) { continue }
            if ($file.BaseName -match '(?:^|[-_.])(amd64|x64|arm64|x86)(?:[-_.]|$)') {
                $target = if ($Matches[1] -eq 'x64') { 'amd64' } else { $Matches[1] }
                if ($target -ne $architecture) {
                    $results.Add(@{ title = $file.Name; status = 'not_applicable' })
                    continue
                }
            }
            $priority = if ($file.BaseName -match '(?i)SSU|ServicingStack') { 0 } else { 1 }
            [pscustomobject]@{ file = $file; rank = $priority }
        }
    )
    if (-not $packages.Count -and -not $results.Count) { throw '目录中没有符合所选 KB 编号的安装包。' }
    $reboot = $false
    $completed = 0
    foreach ($package in ($packages | Sort-Object rank, @{Expression={$_.file.Name}})) {
        $file = $package.file
        $completed++
        Write-Log -LogFile $logFile -Level INFO -Message "正在处理 $completed/$($packages.Count)。$($file.Name)"
        if ($file.Extension -eq '.cab' -or $build -ge 26100) {
            $tool = Join-Path $env:SystemRoot 'System32\dism.exe'
            $arguments = '/Online /Add-Package /NoRestart /PackagePath:"{0}"' -f $file.FullName
        } else {
            $tool = Join-Path $env:SystemRoot 'System32\wusa.exe'
            $arguments = '"{0}" /quiet /norestart' -f $file.FullName
        }
        try {
            $process = Start-Process -FilePath $tool -ArgumentList $arguments -NoNewWindow -Wait -PassThru
            $entry = Get-OfflinePatchResult $process.ExitCode
            $entry.title = $file.Name
            $results.Add($entry)
            $reboot = $reboot -or $entry.reboot_required
            $level = if ($entry.status -in 'failed','pending_reboot') { 'WARN' } else { 'OK' }
            Write-Log -LogFile $logFile -Level $level -Message "$($file.Name)（$($entry.status)，$($entry.code)）"
        } catch {
            $results.Add(@{ title = $file.Name; status = 'failed'; message = $_.Exception.Message })
            Write-Log -LogFile $logFile -Level WARN -Message "$($file.Name)。$($_.Exception.Message)"
        }
    }
    Write-PatchInstallResult -Results $results.ToArray() -RebootRequired $reboot
} catch { Write-PatchError $_ $logFile; exit 1 }
