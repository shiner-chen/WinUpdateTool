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
    $ids = @(Get-PatchSelection $Selection)
    if ($Directory -notmatch '^[a-zA-Z]:[\\/]') { throw '请输入 Windows 本地补丁目录的绝对路径。' }
    $directoryPath = [IO.Path]::GetFullPath($Directory)
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($directoryPath))
    if ($drive.DriveType -eq 'Network') { throw '请将离线补丁复制到本机的普通目录。' }
    $emptyMessage = "离线补丁目录中没有发现可以安装的补丁包。目录：$directoryPath"
    try { $root = Get-Item -LiteralPath $directoryPath }
    catch [System.Management.Automation.ItemNotFoundException] {
        Write-JsonOutput -Success $true -Message $emptyMessage -Data @{ no_packages = $true; patches = @(); reboot_required = $false }
        return
    }
    if ($root -isnot [IO.DirectoryInfo]) { throw '请选择包含 MSU 或 CAB 文件的目录。' }
    for ($parent = $root; $null -ne $parent; $parent = $parent.Parent) {
        if ($parent.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
            throw '请将离线补丁复制到本机的普通目录。'
        }
    }
    $catalogPattern = '^(?<kb>KB\d{5,10})-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
    $rootIsCatalogSet = $root.Name -match $catalogPattern
    $directories = @($root)
    if (!$rootIsCatalogSet) {
        $directories += @(Get-ChildItem -LiteralPath $root.FullName -Directory | Where-Object {
            $_.Name -match $catalogPattern -and -not $_.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)
        })
    }
    $architecture = (Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -Name PROCESSOR_ARCHITECTURE).ToLowerInvariant()
    $build = [int](Get-ItemPropertyValue -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name CurrentBuildNumber)
    $results = [Collections.Generic.List[object]]::new()
    $packages = @(
        foreach ($packageDirectory in $directories) {
            $catalogSet = $packageDirectory.Name -match $catalogPattern
            if ($catalogSet -and $ids[0] -ne 'ALL' -and $Matches['kb'] -notin $ids) { continue }
            $items = @(Get-ChildItem -LiteralPath $packageDirectory.FullName -Force)
            $candidates = @($items | Where-Object {
                $_ -is [IO.FileInfo] -and $_.Extension -in '.msu','.cab' -and
                    -not $_.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)
            })
            $compatible = @(foreach ($file in $candidates) {
                $nameIds = @([regex]::Matches($file.BaseName, '(?i)(?<![A-Z0-9])KB\d{5,10}(?![A-Z0-9])') | ForEach-Object { $_.Value.ToUpperInvariant() })
                if (!$catalogSet -and $ids[0] -ne 'ALL' -and -not @($nameIds | Where-Object { $_ -in $ids }).Count) { continue }
                if ($file.BaseName -match '(?:^|[-_.])(amd64|x64|arm64|x86)(?:[-_.]|$)') {
                    $target = if ($Matches[1] -eq 'x64') { 'amd64' } else { $Matches[1] }
                    if ($target -ne $architecture) {
                        $results.Add(@{ title = $file.Name; status = 'not_applicable' })
                        continue
                    }
                }
                $file
            })
            if ($catalogSet -and $compatible.Count -ne $candidates.Count) { continue }
            if ($catalogSet -and $build -ge 26100 -and $compatible.Count -gt 1 -and
                !@($compatible | Where-Object Extension -ne '.msu').Count) {
                if ($items.Count -ne $compatible.Count) {
                    $results.Add(@{ title = $packageDirectory.Name; status = 'failed'; message = '检查点补丁目录应只包含该组 MSU 文件。' })
                    continue
                }
                # DISM discovers prerequisites and applies each MSU in the required order.
                [pscustomobject]@{ file = $packageDirectory; rank = 1 }
                continue
            }
            foreach ($file in $compatible) {
                $priority = if ($file.BaseName -match '(?i)SSU|ServicingStack') { 0 } else { 1 }
                [pscustomobject]@{ file = $file; rank = $priority }
            }
        }
    )
    if (-not $packages.Count -and -not $results.Count) {
        Write-JsonOutput -Success $true -Message $emptyMessage -Data @{ no_packages = $true; patches = @(); reboot_required = $false }
        return
    }
    if ($packages.Count) { Assert-Admin | Out-Null }
    $reboot = $false
    $completed = 0
    foreach ($package in ($packages | Sort-Object rank, @{Expression={$_.file.Name}})) {
        $file = $package.file
        $completed++
        Write-Log -LogFile $logFile -Level INFO -Message "正在处理 $completed/$($packages.Count)。$($file.Name)"
        if ($file -is [IO.DirectoryInfo] -or $file.Extension -eq '.cab' -or $build -ge 26100) {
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
