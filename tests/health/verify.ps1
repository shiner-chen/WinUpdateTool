Add-Type -AssemblyName System.Numerics
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../scripts/health/checks.ps1"
. "$PSScriptRoot/../../scripts/health/report.ps1"
function Assert-Equal($actual, $expected) { if ($actual -cne $expected) { throw "Expected '$expected', got '$actual'." } }
Assert-Equal (Get-HealthDeviceStatus @(@{ code = 22 })) 'pass'
Assert-Equal (Get-HealthDeviceStatus @(@{ code = 28 })) 'error'
Assert-Equal (Get-HealthDiskStatus @(@{ smart = $null; health = 'Healthy' })) 'unknown'
Assert-Equal (Get-HealthDiskStatus @(@{ smart = $false; health = 'Healthy' })) 'error'
Assert-Equal (Get-HealthDiskStatus @(@{ smart = $true; life_remaining_pct = 5; health = 'Healthy' })) 'warning'
Assert-Equal (Convert-HealthCounter '18446744073709551617' 512000) '9444732965739290427904000'
$disk = Convert-MonitorHealthDisk ('{"number":0,"model":"Fixture NVMe","health":"healthy","nvme_status":"read","smartctl_status":"denied","metrics":{"critical_warning":{"value":0,"source":"NVMe"},"bytes_written":{"value":"9444732965739290427904000","source":"NVMe"},"interface_crc_errors":{"value":"0","source":"smartctl"},"offline_uncorrectable_sectors":{"value":"1","source":"smartctl"}}}' | ConvertFrom-Json)
Assert-Equal $disk.smart $true
Assert-Equal $disk.bytes_written '9444732965739290427904000'
Assert-Equal $disk.metric_sources.bytes_written 'NVMe'
Assert-Equal $disk.interface_crc_errors '0'
Assert-Equal $disk.smartctl_status 'denied'
Assert-Equal (Get-HealthDiskStatus @($disk)) 'warning'
$unknownDisk = Convert-MonitorHealthDisk ('{"number":1,"health":"healthy","smartctl_status":"standby","metrics":{}}' | ConvertFrom-Json)
Assert-Equal (Get-HealthDiskStatus @($unknownDisk)) 'unknown'
$diskReport = Format-HealthReport @{ items = @(@{ status = 'warning'; detail = @{ disks = @($disk) } }) } json | ConvertFrom-Json
Assert-Equal $diskReport.items[0].detail.disks[0].bytes_written $disk.bytes_written
$licenses = @(
    [pscustomobject]@{ Name = 'Windows(R), Professional edition'; LicenseStatus = 1 }
    [pscustomobject]@{ Name = 'Windows(R), Enterprise edition'; LicenseStatus = 0 }
    [pscustomobject]@{ LicenseFamily = 'Enterprise'; LicenseIsAddon = $true; LicenseStatus = 1 }
)
Assert-Equal (Get-HealthActivationStatus Enterprise $licenses).status 'warning'
Assert-Equal (Get-HealthActivationStatus Professional $licenses).status 'pass'
Assert-Equal (Get-HealthActivationStatus Education $licenses).status 'unknown'
$snapshot = @{ machine = '<script>'; run_id = 'test'; state = 'complete'; items = @(@{ name = 'Test'; status = 'pass'; detail = @{ value = '<unsafe>' } }) }
$html = Format-HealthReport $snapshot html
if ($html -match '<script>|<unsafe>' -or $html -notmatch '&lt;script&gt;') { throw 'Report data was not HTML escaped' }
$missingState = Join-Path $PSScriptRoot ([guid]::NewGuid().ToString())
$current = & "$PSScriptRoot/../../scripts/health/check.ps1" -Action Current -StateDirectory $missingState | ConvertFrom-Json
if (!$current.success -or $null -ne $current.data.snapshot) { throw 'New installations must return a null snapshot.' }
$state = Join-Path ([IO.Path]::GetTempPath()) ('adlink-health-test-' + [guid]::NewGuid().ToString('N'))
$entryPoint = Join-Path $PSScriptRoot '../../scripts/health/check.ps1'
function Invoke-HealthAction($action, [switch]$autoExport) {
    $result = & $entryPoint -Action $action -StateDirectory $state -AutoExport:$autoExport | ConvertFrom-Json
    if (!$result.success) { throw $result.message }
    $result.data
}
try {
    Assert-Equal (Invoke-HealthAction GetSettings).auto_export $false
    Assert-Equal (Invoke-HealthAction SetSettings -AutoExport).auto_export $true
    Assert-Equal (Invoke-HealthAction GetSettings).auto_export $true
    Assert-Equal (Invoke-HealthAction SetSettings).auto_export $false
    $runId = [guid]::NewGuid().ToString()
    $fixture = @{ run_id = $runId; state = 'running'; items = @(@{ status = 'pass' },@{ status = 'running' },@{ status = 'pending' }) }
    $fixture | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $state 'current.json') -Encoding UTF8
    $guard = [IO.File]::Open((Join-Path $state 'check.lock'),'OpenOrCreate','ReadWrite','None')
    try {
        Assert-Equal (Invoke-HealthAction Run).snapshot.run_id $runId
        Assert-Equal (Invoke-HealthAction Current).snapshot.state 'running'
    } finally { $guard.Dispose() }
    $recovered = (Invoke-HealthAction Current).snapshot
    Assert-Equal $recovered.state 'interrupted'
    Assert-Equal $recovered.items[0].status 'pass'
    Assert-Equal @($recovered.items | Where-Object source_status -eq 'interrupted').Count 2
    Assert-Equal (Test-Path -LiteralPath (Join-Path $state "$runId.json")) $true
    $export = Join-Path $PSScriptRoot '../../scripts/health/export.ps1'
    $previousReportDirectory = $env:ADLINK_HEALTH_REPORT_DIR
    $reportDirectory = Join-Path $state 'reports'
    try {
        $env:ADLINK_HEALTH_REPORT_DIR = $reportDirectory
        foreach ($format in 'html','txt','json') {
            $result = & $export -RunId $runId -Format $format -StateDirectory $state -Save | ConvertFrom-Json
            Assert-Equal $result.success $true
            Assert-Equal $result.data.path (Join-Path $reportDirectory "Adlink-Health-$runId.$format")
            Assert-Equal ([IO.File]::ReadAllText($result.data.path).Contains($runId)) $true
        }
        $automaticDirectory = Save-HealthReports $recovered
        Assert-Equal $automaticDirectory $reportDirectory
    } finally {
        $env:ADLINK_HEALTH_REPORT_DIR = $previousReportDirectory
        if ([IO.Directory]::Exists($reportDirectory)) {
            foreach ($file in [IO.Directory]::EnumerateFiles($reportDirectory)) { [IO.File]::Delete($file) }
            [IO.Directory]::Delete($reportDirectory)
        }
    }
} finally {
    foreach ($file in 'settings.json','check.lock','current.json',"$runId.json") {
        $path = Join-Path $state $file
        if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
    }
    if ([IO.Directory]::Exists($state)) { [IO.Directory]::Delete($state) }
}
'Health rules, report, and run lifecycle tests passed.'
