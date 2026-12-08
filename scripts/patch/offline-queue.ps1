#Requires -Version 5.1

$offlineQueuePath = Join-Path $env:LOCALAPPDATA 'ADLINK Maintenance Tool\offline-patch-queue.json'
$offlineCatalogPattern = '^(?<kb>KB\d{5,10})-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$'

function Lock-OfflinePatchQueue {
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $offlineQueuePath))
    [IO.File]::Open($offlineQueuePath + '.lock', [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write, [IO.FileShare]::None)
}

function Read-OfflinePatchQueue {
    if (Test-Path -LiteralPath $offlineQueuePath) {
        $queue = Get-Content -LiteralPath $offlineQueuePath -Raw -Encoding UTF8 | ConvertFrom-Json
        Resolve-OfflinePatchQueueResults $queue
        $queue
    }
}

function Save-OfflinePatchQueue($Queue) {
    $directory = Split-Path -Parent $offlineQueuePath
    [void][IO.Directory]::CreateDirectory($directory)
    $temporary = Join-Path $directory ('.patch-queue-' + [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($temporary, ($Queue | ConvertTo-Json -Depth 16 -Compress), [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($offlineQueuePath)) {
            [IO.File]::Replace($temporary, $offlineQueuePath, ($temporary + '.bak'))
        } else {
            [IO.File]::Move($temporary, $offlineQueuePath)
        }
    } finally {
        [IO.File]::Delete($temporary)
        [IO.File]::Delete($temporary + '.bak')
    }
}

function Get-OfflinePatchBoot {
    (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().Ticks.ToString()
}

function Test-WindowsPatchRebootPending {
    (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
    (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
}

function Test-InstalledPatchEvent($Event) {
    $Event -and $Event.Id -eq 2 -and $Event.Properties.Count -ge 4 -and
        $Event.Properties[1].Value -eq '5112' -and $Event.Properties[3].Value -eq '0x0'
}

function Test-OfflinePatchInstalled([string]$Kb, [long]$Boot) {
    if (!$Kb) { return $false }
    $hotfix = try { Get-HotFix -Id $Kb -ErrorAction Stop } catch { $null }
    if ($hotfix) { return $true }
    if (!$Boot) { return $false }

    $event = Get-WinEvent -FilterHashtable @{
        LogName = 'Setup'; ProviderName = 'Microsoft-Windows-Servicing'; Id = @(2,3)
        StartTime = [datetime]::new($Boot, [DateTimeKind]::Utc)
    } -ErrorAction SilentlyContinue | Where-Object {
        $_.Properties.Count -gt 0 -and $_.Properties[0].Value -eq $Kb
    } | Select-Object -First 1
    Test-InstalledPatchEvent $event
}

function Resolve-OfflinePatchQueueResults($Queue) {
    if (!$Queue.boot -or (Test-WindowsPatchRebootPending)) { return }

    $confirmed = $false
    foreach ($result in @($Queue.results | Where-Object status -eq 'failed')) {
        if ($result.title -match $offlineCatalogPattern -and $result.PSObject.Properties['code'] -and
            $result.code -in '0x00000228','0x80070228' -and (Test-OfflinePatchInstalled $result.kb $Queue.boot)) {
            $confirmed = $true
            $result.status = 'installed'
            $result.reboot_required = $false
            $result.message = "Windows 已确认 $($result.kb) 安装完成。原 DISM 批处理错误保留供诊断。"
        }
    }
    if ($confirmed -and !@($Queue.results | Where-Object reboot_required -eq $true).Count) {
        $Queue.boot = $null
    }
}

function Get-OfflinePatchQueueWaitReason($Queue) {
    if (Test-WindowsPatchRebootPending) { return 'windows_pending' }
    if ($Queue.boot -and $Queue.boot -eq (Get-OfflinePatchBoot)) { return 'same_boot' }
    return $null
}

function Get-OfflinePatchQueueStatus($Queue) {
    if ($null -eq $Queue) { return @{ queue = $null } }
    $waitReason = Get-OfflinePatchQueueWaitReason $Queue
    $planRun = $null
    # Earlier versions could serialize a manual installation's absent plan as {}.
    if ($Queue.plan_run -and $Queue.plan_run.PSObject.Properties['entries']) {
        $planRun = $Queue.plan_run
    }
    @{
        queue = @{
            waiting = [bool]$waitReason
            wait_reason = $waitReason
            remaining = @($Queue.remaining).Count
            patches = @($Queue.results)
            plan_run = $planRun
        }
    }
}

function Get-OfflinePatchQueueItem($Package) {
    $file = $Package.file
    $items = if ($file -is [IO.DirectoryInfo]) {
        Get-ChildItem -LiteralPath $file.FullName -File | Sort-Object Name
    } else { $file }
    $signature = @($items | ForEach-Object { '{0}:{1}:{2}' -f $_.Name, $_.Length, $_.LastWriteTimeUtc.Ticks }) -join "\n"
    @{ path = $file.FullName; signature = $signature }
}

function Write-OfflinePatchPaused($Queue) {
    $status = (Get-OfflinePatchQueueStatus $Queue).queue
    $message = if ($status.waiting) { '补丁安装已暂停，请手动重启 Windows。' } else { '有一批离线补丁等待继续。' }
    Write-JsonOutput -Success $true -Message $message -Data @{
        paused = $true
        reboot_required = $status.waiting
        remaining = $status.remaining
        patches = $status.patches
    }
}

function Update-PatchResultsAfterReboot($Queue) {
    $bootTime = [datetime]::new([long](Get-OfflinePatchBoot), [DateTimeKind]::Utc)
    $events = @(Get-WinEvent -FilterHashtable @{
        LogName = 'Setup'; ProviderName = 'Microsoft-Windows-Servicing'; Id = @(2,3); StartTime = $bootTime
    } -ErrorAction SilentlyContinue)
    foreach ($result in @($Queue.results | Where-Object status -eq 'pending_reboot')) {
        $event = $events | Where-Object {
            $result.kb -and $_.Properties.Count -gt 0 -and $_.Properties[0].Value -eq $result.kb
        } | Select-Object -First 1
        $result.status = if (Test-InstalledPatchEvent $event) { 'installed' }
            elseif ($event -and $event.Id -eq 3) { 'failed' }
            else { 'verify_after_reboot' }
        $result.message = switch ($result.status) {
            'installed' { 'Windows 已确认重启后安装完成。' }
            'failed' { 'Windows 记录了重启后的安装失败。' }
            default { '重启已完成，请在已安装补丁中确认该项。' }
        }
    }
}
