#Requires -Version 5.1
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$PluginDirectory)

$ErrorActionPreference = 'Stop'
$manifest = Get-Content -LiteralPath "$PSScriptRoot/../../tools/manifest.json" -Raw | ConvertFrom-Json
if ($manifest.version -ne 1) { throw 'Unexpected plugin manifest version.' }

function Test-PluginHash($component, [string]$expected) {
    $path = Join-Path $PluginDirectory ([IO.Path]::GetFileName($component.entrypoint))
    (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -eq $expected
}

function Read-Probe([string]$name) {
    Get-Content -LiteralPath "$PSScriptRoot/fixtures/$name.ndjson" | ConvertFrom-Json
}

$validation = @(foreach ($component in $manifest.components) {
    foreach ($artifact in $component.artifacts | Where-Object distribution -eq 'validation') { $artifact }
})
foreach ($component in $validation) {
    if (!(Test-PluginHash $component $component.files[0].sha256)) { throw "Hash mismatch for $($component.entrypoint)." }
    $differentHash = '0' * 64
    if (Test-PluginHash $component $differentHash) { throw "Invalid hash accepted for $($component.id)." }
    $bytes = [IO.File]::ReadAllBytes((Join-Path $PluginDirectory ([IO.Path]::GetFileName($component.entrypoint))))
    $header = [BitConverter]::ToInt32($bytes, 60)
    if ([BitConverter]::ToUInt16($bytes, $header + 4) -ne 0x8664) { throw "Expected x64 for $($component.id)." }
}

$engine = $manifest.components | Where-Object id -eq 'stresslab-engine'
if ((Read-Probe 'cpu-info').engine -ne $engine.artifacts[0].version) { throw 'Engine version does not match the manifest.' }
foreach ($workload in 'cpu-stop', 'cache', 'fma', 'ram-256') {
    $events = @(Read-Probe $workload)
    if (!($events | Where-Object type -eq 'start') -or $events[-1].result -ne 'pass') { throw "Missing successful outcome for $workload." }
    if (!($events | Where-Object { $_.type -in 'cpu_stats','mem_stats' -and $_.final })) { throw "Missing final statistics for $workload." }
}
if (@(Read-Probe 'cpu-stop')[-1].reason -ne 'stopped') { throw 'Expected manual stop outcome.' }
$fault = @(Read-Probe 'cpu-fault')
if (!($fault | Where-Object type -eq 'cpu_error') -or $fault[-1].errors -ne 1 -or $fault[-1].result -ne 'fail') { throw 'Missing the known error outcome.' }
$gpu = Read-Probe 'gpu-list'
$vulkan = @(Read-Probe 'gpu-vulkan')
if ($vulkan[0].name -ne $gpu.name -or $vulkan[-1].event -ne 'done' -or $vulkan[-1].checks -lt 1) { throw 'Missing GPU identity or verified Vulkan work.' }
if (@(Read-Probe 'gpu-dx12')[-1].event -ne 'device_lost') { throw 'Missing DirectX device loss outcome.' }

'Plugin fingerprints, x64 headers, and CPU/RAM/GPU protocol evidence passed.'
