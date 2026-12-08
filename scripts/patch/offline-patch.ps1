#Requires -Version 5.1
param(
    [string]$Directory,
    [string]$Selection = 'all',
    [switch]$TrackQueue,
    [switch]$QueueStatus,
    [switch]$ResumeQueue,
    [switch]$PlanInput
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\common\json-output.ps1')
. (Join-Path $PSScriptRoot '..\common\logger.ps1')
. (Join-Path $PSScriptRoot '..\common\admin-check.ps1')
. (Join-Path $PSScriptRoot 'patch-identity.ps1')
. (Join-Path $PSScriptRoot 'offline-queue.ps1')
$logFile = Get-MaintenanceLogPath 'offline-patch.log'

function Invoke-OfflinePatchInstaller {
    param([string]$FilePath, [string]$Arguments, [string]$ProgressPrefix)

    $startInfo = [Diagnostics.ProcessStartInfo]::new($FilePath, $Arguments)
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    # DISM writes redirected text in the Windows ANSI code page. The script's output is UTF-8.
    $startInfo.StandardOutputEncoding = [Text.Encoding]::GetEncoding(0)
    $startInfo.StandardErrorEncoding = $startInfo.StandardOutputEncoding

    $process = [Diagnostics.Process]::Start($startInfo)
    try {
        $standardError = $process.StandardError.ReadToEndAsync()
        $lastPercent = ''
        while ($null -ne ($line = $process.StandardOutput.ReadLine())) {
            if ($line -match '^\s*\[\s*=*\s*(?<percent>\d{1,3}(?:[.,]\d+)?)%\s*=*\s*\]\s*$') {
                $percent = $Matches['percent'].Replace(',', '.')
                if ($percent -ne $lastPercent) {
                    [Console]::WriteLine("$ProgressPrefix $percent%")
                    $lastPercent = $percent
                }
            } else {
                [Console]::WriteLine($line)
            }
        }
        $process.WaitForExit()
        $errorText = $standardError.GetAwaiter().GetResult()
        if ($errorText) { [Console]::WriteLine($errorText.TrimEnd()) }
        return $process.ExitCode
    } finally {
        $process.Dispose()
    }
}

$queueLock = $null
try {
    if ($QueueStatus) {
        Write-JsonOutput -Success $true -Message '已读取离线补丁进度。' -Data (Get-OfflinePatchQueueStatus (Read-OfflinePatchQueue))
        return
    }
    $queue = $null
    if ($TrackQueue -or $ResumeQueue) {
        $queueLock = Lock-OfflinePatchQueue
        $queue = Read-OfflinePatchQueue
    }
    if ($queue -and (!$ResumeQueue -or (Get-OfflinePatchQueueWaitReason $queue))) {
        Write-OfflinePatchPaused $queue
        return
    }
    if ($ResumeQueue) {
        if (!$queue) { throw '没有可继续的离线补丁安装。' }
        if (!@($queue.remaining).Count) {
            Assert-Admin | Out-Null
            if ($queue.boot) { Update-PatchResultsAfterReboot $queue }
            [IO.File]::Delete($offlineQueuePath)
            Write-PatchInstallResult -Results @($queue.results) -RebootRequired $false
            return
        }
        $Directory = $queue.directory
        $Selection = $queue.selection
    }
    $ids = @(Get-PatchSelection $Selection)
    if ($Directory -notmatch '^[a-zA-Z]:[\\/]') { throw '请输入 Windows 本地补丁目录的绝对路径。' }
    $directoryPath = [IO.Path]::GetFullPath($Directory)
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($directoryPath))
    if ($drive.DriveType -eq 'Network') { throw '请将离线补丁复制到本机的普通目录。' }
    $emptyMessage = "离线补丁目录中没有发现可以安装的补丁包。目录：$directoryPath"
    try { $root = Get-Item -LiteralPath $directoryPath }
    catch [System.Management.Automation.ItemNotFoundException] {
        if ($ResumeQueue) { throw "请恢复原离线补丁目录后继续。$directoryPath" }
        Write-JsonOutput -Success $true -Message $emptyMessage -Data @{ no_packages = $true; patches = @(); reboot_required = $false }
        return
    }
    if ($root -isnot [IO.DirectoryInfo]) { throw '请选择包含 MSU 或 CAB 文件的目录。' }
    for ($parent = $root; $null -ne $parent; $parent = $parent.Parent) {
        if ($parent.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
            throw '请将离线补丁复制到本机的普通目录。'
        }
    }
    $rootIsCatalogSet = $root.Name -match $offlineCatalogPattern
    $directories = @($root)
    if (!$rootIsCatalogSet) {
        $directories += @(Get-ChildItem -LiteralPath $root.FullName -Directory | Where-Object {
            $_.Name -match $offlineCatalogPattern -and -not $_.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)
        })
    }
    $architecture = (Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -Name PROCESSOR_ARCHITECTURE).ToLowerInvariant()
    $build = [int](Get-ItemPropertyValue -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name CurrentBuildNumber)
    $results = [Collections.Generic.List[object]]::new()
    $packages = @(
        foreach ($packageDirectory in $directories) {
            $catalogSet = $packageDirectory.Name -match $offlineCatalogPattern
            $targetKb = if ($catalogSet) { $Matches['kb'] }
            if ($catalogSet -and $ids[0] -ne 'ALL' -and $targetKb -notin $ids) { continue }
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
                $targetPattern = '(?i)(?<![A-Z0-9])' + [regex]::Escape($targetKb) + '(?![A-Z0-9])'
                $confirmedTarget = if ($compatible.BaseName -match $targetPattern) { $targetKb }
                [pscustomobject]@{ file = $packageDirectory; rank = 1; target_kb = $confirmedTarget }
                continue
            }
            foreach ($file in $compatible) {
                $priority = if ($file.BaseName -match '(?i)SSU|ServicingStack') { 0 } else { 1 }
                $fileIds = [regex]::Matches($file.BaseName, '(?i)(?<![A-Z0-9])KB\d{5,10}(?![A-Z0-9])')
                $fileKb = if ($fileIds.Count -eq 1) { $fileIds[0].Value.ToUpperInvariant() }
                [pscustomobject]@{ file = $file; rank = $priority; target_kb = $fileKb }
            }
        }
    )
    if (!$ResumeQueue -and -not $packages.Count -and -not $results.Count) {
        Write-JsonOutput -Success $true -Message $emptyMessage -Data @{ no_packages = $true; patches = @(); reboot_required = $false }
        return
    }
    $packages = @($packages | Sort-Object rank, @{Expression={$_.file.Name}})
    if ($packages.Count -or $ResumeQueue) { Assert-Admin | Out-Null }
    $boot = $null
    if ($ResumeQueue) {
        $available = @{}
        foreach ($package in $packages) { $available[$package.file.FullName] = $package }
        $packages = @(foreach ($item in $queue.remaining) {
            $package = $available[$item.path]
            if (!$package -or (Get-OfflinePatchQueueItem $package).signature -cne $item.signature) {
                throw "离线补丁已移动或修改，请恢复原文件后继续。$($item.path)"
            }
            $package
        })
        $results.Clear()
        if ($queue.boot) { Update-PatchResultsAfterReboot $queue }
        foreach ($entry in $queue.results) { $results.Add($entry) }
    }
    if ($TrackQueue -and !$ResumeQueue -and $packages.Count) {
        $planRun = $null
        if ($PlanInput) {
            [Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
            $planRun = [Console]::In.ReadToEnd() | ConvertFrom-Json
        }
        $queue = [pscustomobject]@{
            directory = $directoryPath; selection = $Selection; boot = $null
            remaining = @($packages | ForEach-Object { Get-OfflinePatchQueueItem $_ })
            results = $results.ToArray(); plan_run = $planRun
        }
    }
    if ($queue -and $packages.Count) {
        $boot = Get-OfflinePatchBoot
        $queue.boot = $null
        Save-OfflinePatchQueue $queue
        if (Test-WindowsPatchRebootPending) {
            $queue.boot = $boot
            Save-OfflinePatchQueue $queue
            Write-OfflinePatchPaused $queue
            return
        }
    }
    $reboot = $false
    $completed = 0
    foreach ($package in $packages) {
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
            if ($file -is [IO.DirectoryInfo] -and (Test-OfflinePatchInstalled $package.target_kb $boot)) {
                $entry = @{
                    status = 'already_installed'
                    code = $null
                    reboot_required = $false
                    message = "Windows 已确认 $($package.target_kb) 安装完成，已跳过该补丁组。"
                }
            } else {
                $progressPrefix = "离线补丁安装进度 $completed/$($packages.Count)"
                [Console]::WriteLine($progressPrefix)
                $startedAt = Get-Date
                $exitCode = Invoke-OfflinePatchInstaller -FilePath $tool -Arguments $arguments -ProgressPrefix $progressPrefix
                $entry = Get-OfflinePatchResult $exitCode
                $entry.message = $null
                if ($file -is [IO.DirectoryInfo] -and $entry.status -eq 'failed' -and $package.target_kb -and
                    (Test-PatchRebootPending -Kb $package.target_kb -StartTime $startedAt -EndTime (Get-Date))) {
                    $entry.status = 'pending_reboot'
                    $entry.reboot_required = $true
                    $entry.message = "$($package.target_kb) 已由 Windows 处理，等待重启。DISM 同批处理报错，详情见上方日志。"
                }
            }
            $entry.title = $file.Name
            $entry.kb = $package.target_kb
            if ($queue -and (Test-WindowsPatchRebootPending) -and $entry.status -ne 'pending_reboot') {
                # A system-wide reboot requirement alone does not establish this package's outcome.
                $entry.reboot_required = $true
            }
            $results.Add($entry)
            $reboot = $reboot -or $entry.reboot_required
            $level = if ($entry.status -in 'failed','pending_reboot') { 'WARN' } else { 'OK' }
            $details = @($entry.status, $entry.code | Where-Object { $_ }) -join '，'
            Write-Log -LogFile $logFile -Level $level -Message "$($file.Name)（$details）"
        } catch {
            $results.Add(@{ title = $file.Name; status = 'failed'; message = $_.Exception.Message })
            Write-Log -LogFile $logFile -Level WARN -Message "$($file.Name)。$($_.Exception.Message)"
        }
        if ($queue) {
            $queue.results = $results.ToArray()
            $queue.remaining = @($queue.remaining | Select-Object -Skip 1)
            $queue.boot = if ($reboot -or (Test-WindowsPatchRebootPending)) { $boot }
            Save-OfflinePatchQueue $queue
            if ($queue.boot) {
                Write-OfflinePatchPaused $queue
                return
            }
        }
    }
    if ($queue) { [IO.File]::Delete($offlineQueuePath) }
    Write-PatchInstallResult -Results $results.ToArray() -RebootRequired $reboot
} catch { Write-PatchError $_ $logFile; exit 1 } finally {
    if ($queueLock) { $queueLock.Dispose() }
}
