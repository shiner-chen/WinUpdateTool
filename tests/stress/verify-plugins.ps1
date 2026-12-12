#Requires -Version 5.1
[CmdletBinding()]
param([string]$PluginDirectory)

$ErrorActionPreference = 'Stop'
$toolsRoot = Join-Path $PSScriptRoot '../../tools'
$manifest = Get-Content -LiteralPath (Join-Path $toolsRoot 'manifest.json') -Raw | ConvertFrom-Json
if ($manifest.version -ne 1) { throw 'Unexpected plugin manifest version.' }

function Read-Probe([string]$name) {
    Get-Content -LiteralPath "$PSScriptRoot/fixtures/$name.ndjson" | ConvertFrom-Json
}

$validation = @(foreach ($component in $manifest.components) {
    foreach ($artifact in $component.artifacts | Where-Object distribution -eq 'validation') { $artifact }
})
foreach ($artifact in $validation) {
    $path = if ($PluginDirectory) {
        Join-Path $PluginDirectory ([IO.Path]::GetFileName($artifact.entrypoint))
    } else {
        Join-Path $toolsRoot $artifact.entrypoint
    }
    $expected = ($artifact.files | Where-Object path -eq $artifact.entrypoint).sha256
    if ((Get-FileHash -LiteralPath $path).Hash -ne $expected) { throw "Hash mismatch for $path." }
    $bytes = [IO.File]::ReadAllBytes($path)
    $header = [BitConverter]::ToInt32($bytes, 60)
    if ([BitConverter]::ToUInt16($bytes, $header + 4) -ne 0x8664) { throw "Expected x64 for $path." }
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
