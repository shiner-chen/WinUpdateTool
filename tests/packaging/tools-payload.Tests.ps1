#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../installer/tools-payload.ps1"

$repoTools = (Resolve-Path "$PSScriptRoot/../../tools").Path
$workspace = Join-Path ([IO.Path]::GetTempPath()) ('adlink-tools-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $workspace | Out-Null
try {
    $sample = Join-Path $workspace 'helper.bin'
    Set-Content -LiteralPath $sample -Value 'Fixture bytes'
    $hash = (Get-FileHash -LiteralPath $sample).Hash
    $fixture = Join-Path $workspace 'manifest.json'
    @{
        version = 1
        components = @(@{
            id = 'test-helper'; capabilities = @('fixture')
            artifacts = @(@{
                rid = 'linux-x64'; package_targets = @('linux-x64'); distribution = 'required'; version = '1'
                source = 'fixture'; license = 'fixture'; entrypoint = 'helper.bin'
                files = @(@{ path = 'helper.bin'; sha256 = $hash })
            })
        })
    } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $fixture
    $linux = Join-Path $workspace 'linux'
    Copy-ToolsPayload -ToolsRoot $workspace -Target 'linux-x64' -Destination $linux
    if (!(Test-Path -LiteralPath (Join-Path $linux 'helper.bin'))) { throw 'Linux target is missing its artifact.' }
    $xdest = Join-Path $workspace 'excluded'
    Copy-ToolsPayload -ToolsRoot $workspace -Target 'win-x64' -Destination $xdest
    if (Test-Path -LiteralPath (Join-Path $xdest 'helper.bin')) { throw 'Linux artifact leaked into Windows payload.' }

    foreach ($target in 'win-x64','win-arm64') {
        $dest = Join-Path $workspace $target
        Copy-ToolsPayload -ToolsRoot $repoTools -Target $target -Destination $dest
        $manifest = Get-Content -LiteralPath (Join-Path $dest 'manifest.json') -Raw | ConvertFrom-Json
        if ($manifest.target -ne $target -or @($manifest.components).Count -ne 1) { throw "Wrong components for $target." }
        if ($manifest.components[0].artifacts[0].rid -ne 'win-x86') { throw "Expected compatible x86 smartctl in $target." }
        foreach ($file in 'smartctl.exe','drivedb.h','COPYING','smartmontools-7.5.tar.gz') {
            if (!(Test-Path -LiteralPath (Join-Path $dest "smartmontools/$file"))) { throw "Missing $file in $target." }
        }
        foreach ($folder in 'presentmon','stresslab','memtest-vulkan') {
            if (Test-Path -LiteralPath (Join-Path $dest $folder)) { throw "Unselected $folder appeared in $target." }
        }
    }
    try {
        Copy-ToolsPayload -ToolsRoot $repoTools -Target 'win-x64' -Destination (Join-Path $workspace 'bad') -Inputs @{ presentmon = $sample }
        throw 'Expected a hash error.'
    } catch {
        if ($_.Exception.Message -notmatch 'SHA-256 mismatch') { throw }
    }
    $pe = [byte[]]::new(70)
    [Array]::Copy([byte[]](0x4D,0x5A), 0, $pe, 0, 2)
    [Array]::Copy([BitConverter]::GetBytes([int]64), 0, $pe, 60, 4)
    [Array]::Copy([byte[]](0x50,0x45,0,0,0x64,0x86), 0, $pe, 64, 6)
    [IO.File]::WriteAllBytes((Join-Path $workspace 'adlink-sensors.exe'), $pe)
    Assert-SensorPayloadArchitecture -Directory $workspace -Architecture 'x64'
    try {
        Assert-SensorPayloadArchitecture -Directory $workspace -Architecture 'arm64'
        throw 'An x64 sensor was accepted for ARM64.'
    } catch {
        if ($_.Exception.Message -notmatch 'Expected a Windows arm64') { throw }
    }
    try {
        Copy-ToolsPayload -ToolsRoot $repoTools -Target 'win-arm64' -Destination (Join-Path $workspace 'wrong-target') -Inputs @{ presentmon = $sample }
        throw 'Expected PresentMon platform rejection.'
    } catch {
        if ($_.Exception.Message -notmatch 'unavailable for win-arm64') { throw }
    }
    $stressTools = Join-Path $workspace 'stress-payload'
    Copy-StressToolsPayload -ToolsRoot $repoTools -Destination $stressTools `
        -Inputs @{ presentmon = (Join-Path $repoTools 'presentmon/PresentMon.exe') } `
        -Controller (Join-Path $workspace 'adlink-sensors.exe')
    $stressManifest = Get-Content -LiteralPath (Join-Path $stressTools 'manifest.json') -Raw | ConvertFrom-Json
    foreach ($id in 'presentmon','stresslab-engine','gpu-power-helper','memtest-vulkan') {
        if ($id -notin $stressManifest.components.id) { throw "Missing $id in the x64 stress payload." }
    }
    foreach ($file in 'stress/adlink-stress.exe','stresslab/LICENSE','stresslab/THIRD_PARTY_LICENSES',
        'stresslab/win-x64/stresslab-engine.exe','stresslab/win-x64/gpu_power_helper.exe',
        'memtest-vulkan/win-x64/memtest_vulkan_v0.5.0.exe','presentmon/PresentMon.exe','presentmon/LICENSE.txt') {
        if (!(Test-Path -LiteralPath (Join-Path $stressTools $file) -PathType Leaf)) { throw "Missing $file in the x64 stress payload." }
    }
    'Platform selection, sensor architecture, source files and SHA-256 tests passed.'
} finally {
    $resolved = (Resolve-Path -LiteralPath $workspace).ProviderPath
    if ($resolved -eq $workspace) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
