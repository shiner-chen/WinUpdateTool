#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Run','Current','Item','SensorStatus','InstallSensor','GetSettings','SetSettings')][string]$Action = 'Run',
    [ValidateSet('devices','bios','tpm','secure_boot','microcode','memory','rebar','activation','smart','cpu_idle','disk_space','stability')][string]$Item,
    [switch]$AutoExport,
    [string]$StateDirectory
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../common/json-output.ps1')
. (Join-Path $PSScriptRoot 'checks.ps1')
. (Join-Path $PSScriptRoot 'report.ps1')
. (Join-Path $PSScriptRoot 'sensors.ps1')
Add-Type -AssemblyName System.Numerics
if (!$StateDirectory) { $StateDirectory = Join-Path $env:LOCALAPPDATA 'ADLINK Maintenance Tool\Health' }
$StateDirectory = [IO.Path]::GetFullPath($StateDirectory)

function Read-HealthSnapshot($path) {
    if (![IO.File]::Exists($path)) { return $null }
    $file = [IO.File]::Open($path,'Open','Read','Read, Delete')
    $reader = [IO.StreamReader]::new($file,[Text.Encoding]::UTF8)
    try { $reader.ReadToEnd() | ConvertFrom-Json }
    finally { $reader.Dispose() }
}

function Write-HealthSnapshot($snapshot, $path) {
    $temporary = "$path.$PID.tmp"
    try {
        [IO.File]::WriteAllText($temporary,($snapshot | ConvertTo-Json -Depth 24),[Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($path)) { [IO.File]::Replace($temporary,$path,[NullString]::Value) }
        else { [IO.File]::Move($temporary,$path) }
    } finally { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } }
}

function Recover-HealthSnapshot($path) {
    $snapshot = Read-HealthSnapshot $path
    if ($snapshot.state -eq 'running') {
        $snapshot.state = 'interrupted'
        $snapshot | Add-Member -Force -NotePropertyName finished_at -NotePropertyValue ([DateTimeOffset]::Now.ToString('o'))
        foreach ($entry in $snapshot.items | Where-Object status -in 'pending','running') {
            $entry.status = 'unknown'
            $entry | Add-Member -Force -NotePropertyMembers @{ message = '检查进程已中断。'; source_status = 'interrupted' }
        }
        Write-HealthSnapshot $snapshot (Join-Path $StateDirectory "$($snapshot.run_id).json")
        Write-HealthSnapshot $snapshot $path
    }
    $snapshot
}

function Invoke-HealthItem($id, $timeoutSeconds) {
    $exe = Join-Path $PSHOME 'powershell.exe'
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = [Diagnostics.ProcessStartInfo]::new($exe, ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Action Item -Item {1}' -f $PSCommandPath,$id))
    $process.StartInfo.UseShellExecute = $false
    $process.StartInfo.CreateNoWindow = $true
    $process.StartInfo.RedirectStandardOutput = $true
    $process.StartInfo.RedirectStandardError = $true
    $process.StartInfo.StandardOutputEncoding = [Text.Encoding]::UTF8
    $process.StartInfo.StandardErrorEncoding = [Text.Encoding]::UTF8
    try {
        if (!$process.Start()) { throw '无法启动检查进程。' }
        $output = $process.StandardOutput.ReadToEndAsync()
        $errors = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit($timeoutSeconds * 1000)) {
            # Terminate descendants such as a blocked storage query along with the worker.
            & (Join-Path $env:SystemRoot 'System32/taskkill.exe') /PID $process.Id /T /F 2>$null | Out-Null
            return New-HealthResult unknown '采集超时。' @{} 'Windows' timeout
        }
        if ($process.ExitCode) { throw $errors.Result }
        $output.Result | ConvertFrom-Json
    } catch { New-HealthResult unknown $_.Exception.Message @{} 'Windows' failed }
    finally { $process.Dispose() }
}

try {
    if ($Action -eq 'Item') {
        try { Invoke-HealthCheck $Item | ConvertTo-Json -Depth 18 -Compress }
        catch {
            $status = if ($_.CategoryInfo.Category -eq 'PermissionDenied' -or $_.Exception -is [UnauthorizedAccessException] -or $_.Exception.HResult -eq -2147024891) { 'denied' } else { 'failed' }
            New-HealthResult unknown $_.Exception.Message @{} 'Windows' $status | ConvertTo-Json -Depth 16 -Compress
        }
        return
    }
    if ($Action -eq 'SensorStatus') { Write-JsonOutput -Success $true -Message '传感器状态' -Data (Get-HealthSensorStatus); return }
    if ($Action -eq 'InstallSensor') {
        $state = Get-HealthSensorStatus
        if ($state.driver) { Write-JsonOutput -Success $true -Message 'PawnIO 已安装。' -Data $state; return }
        if (!$state.helper -or !$state.installer) { throw '当前包缺少此架构对应的传感器或驱动组件。' }
        $installer = Join-Path $PSScriptRoot '../../tools/sensors/PawnIO_setup.exe'
        $expected = '1F519A22E47187F70A1379A48CA604981C4FCF694F4E65B734AAA74A9FBA3032'
        if ((Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash -ne $expected -or (Get-AuthenticodeSignature -LiteralPath $installer).Status -ne 'Valid') { throw 'PawnIO 安装器校验失败。' }
        $process = Start-Process -FilePath $installer -ArgumentList '-install','-silent' -Verb RunAs -Wait -PassThru
        $state = Get-HealthSensorStatus
        if ($process.ExitCode -or !$state.driver) { throw "PawnIO 安装未完成，退出码 $($process.ExitCode)。" }
        Write-JsonOutput -Success $true -Message 'PawnIO 已安装。' -Data $state
        return
    }

    if ($Action -in 'GetSettings','SetSettings') {
        $path = Join-Path $StateDirectory 'settings.json'
        $settings = @{ auto_export = $false }
        if ($Action -eq 'SetSettings') {
            [IO.Directory]::CreateDirectory($StateDirectory) | Out-Null
            $settings.auto_export = $AutoExport.IsPresent
            Write-HealthSnapshot $settings $path
        } elseif ([IO.File]::Exists($path)) {
            $settings.auto_export = (Read-HealthSnapshot $path).auto_export -eq $true
        }
        Write-JsonOutput -Success $true -Message '健康检查设置' -Data $settings
        return
    }

    $current = Join-Path $StateDirectory 'current.json'
    if ($Action -eq 'Current') {
        $snapshot = Read-HealthSnapshot $current
        if ($snapshot -and $snapshot.state -eq 'running') {
            try { $guard = [IO.File]::Open((Join-Path $StateDirectory 'check.lock'),'OpenOrCreate','ReadWrite','None') }
            catch [IO.IOException] { $guard = $null }
            if ($guard) {
                try { $snapshot = Recover-HealthSnapshot $current } finally { $guard.Dispose() }
            }
        }
        Write-JsonOutput -Success $true -Message '健康检查状态' -Data @{ snapshot = $snapshot }
        return
    }

    [IO.Directory]::CreateDirectory($StateDirectory) | Out-Null
    try { $guard = [IO.File]::Open((Join-Path $StateDirectory 'check.lock'),'OpenOrCreate','ReadWrite','None') }
    catch [IO.IOException] { Write-JsonOutput -Success $true -Message '已有健康检查正在运行。' -Data @{ snapshot = Read-HealthSnapshot $current }; return }
    try {
        Recover-HealthSnapshot $current | Out-Null
        $catalog = [ordered]@{ devices='设备与驱动'; bios='BIOS 版本'; tpm='TPM'; secure_boot='Secure Boot'; microcode='CPU 微码'; memory='内存配置'; rebar='Resizable BAR'; activation='Windows 激活'; smart='磁盘 SMART'; cpu_idle='CPU 空闲温度'; disk_space='系统盘空间'; stability='近期系统稳定性' }
        $hardware = Get-ItemProperty -LiteralPath 'HKLM:\HARDWARE\DESCRIPTION\System\BIOS' -ErrorAction SilentlyContinue
        $machine = if ($hardware.SystemProductName -and $hardware.SystemProductName -ne 'O.E.M.') { $hardware.SystemProductName } else { $hardware.BIOSVersion }
        $snapshot = @{
            version = '1'; run_id = [guid]::NewGuid().ToString(); state = 'running'; started_at = [DateTimeOffset]::Now.ToString('o'); finished_at = $null
            machine = $machine; export_directory = $null; export_error = $null
            items = @(foreach ($id in $catalog.Keys) { @{ id = $id; name = $catalog[$id]; status = 'pending'; message = ''; detail = $null; source = $null; source_status = $null; collected_at = $null } })
        }
        Write-HealthSnapshot $snapshot $current
        foreach ($entry in $snapshot.items) {
            $entry.status = 'running'
            Write-HealthSnapshot $snapshot $current
            Write-Host ('HEALTH ' + (@{ type = 'progress'; run_id = $snapshot.run_id; item = $entry.id } | ConvertTo-Json -Compress))
            $itemTimeout = if ($entry.id -in 'smart','stability') { 35 } else { 18 }
            $result = Invoke-HealthItem $entry.id $itemTimeout
            if ($result -isnot [Collections.IDictionary]) { foreach ($property in $result.PSObject.Properties) { $entry[$property.Name] = $property.Value } }
            if ($result -is [Collections.IDictionary]) { foreach ($key in $result.Keys) { $entry[$key] = $result[$key] } }
            $entry.collected_at = [DateTimeOffset]::Now.ToString('o')
            Write-HealthSnapshot $snapshot $current
            Write-Host ('HEALTH ' + (@{ type = 'item'; run_id = $snapshot.run_id; item = $entry } | ConvertTo-Json -Depth 18 -Compress))
        }
        $snapshot.state = 'complete'
        $snapshot.finished_at = [DateTimeOffset]::Now.ToString('o')
        if ($AutoExport) {
            try { $snapshot.export_directory = Save-HealthReports $snapshot }
            catch { $snapshot.export_error = $_.Exception.Message }
        }
        Write-HealthSnapshot $snapshot (Join-Path $StateDirectory "$($snapshot.run_id).json")
        Write-HealthSnapshot $snapshot $current
        Write-JsonOutput -Success $true -Message '健康检查完成。' -Data @{ snapshot = $snapshot }
    } finally { $guard.Dispose() }
} catch {
    Write-JsonError -ErrorCode 'HEALTH_FAILED' -Message $_.Exception.Message
    exit 1
}
