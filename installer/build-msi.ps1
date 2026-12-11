#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('arm64', 'x64')]
    [string[]]$Architecture = @('arm64', 'x64'),
    [string]$Wix = 'wix.exe',
    [Parameter(Mandatory=$true)]
    [string]$WebView2Root,
    [string]$OutputDirectory = (Join-Path $PSScriptRoot '..\dist'),
    [switch]$Offline,
    [string]$SensorsDirectory,
    [string]$Arm64SensorsDirectory,
    [string]$PresentMonExecutable
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$wixPath = (Get-Command $Wix -CommandType Application).Source
$runtimeRoot = (Resolve-Path -LiteralPath $WebView2Root).ProviderPath
$repo = Split-Path -Parent $PSScriptRoot
$backend = Join-Path $repo 'backend'
$manifest = Get-Content -LiteralPath (Join-Path $backend 'Cargo.toml') -Raw
$version = [regex]::Match($manifest, '(?m)^version\s*=\s*"(\d+\.\d+\.\d+)"').Groups[1].Value
if (-not $version) { throw 'Cargo.toml must define a three-part MSI product version.' }
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
$workspace = Join-Path $tempRoot ('adlink-msi-' + [guid]::NewGuid().ToString('N'))
$targets = @{ arm64 = 'aarch64-pc-windows-msvc'; x64 = 'x86_64-pc-windows-msvc' }
$backendTarget = Join-Path $workspace 'target'
New-Item -ItemType Directory -Path $workspace, $OutputDirectory -Force | Out-Null
try {
    $source = Join-Path $workspace 'MaintenanceTool.wxs'
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'MaintenanceTool.wxs') -Destination $source
    $payload = Join-Path $workspace 'payload'
    if ($SensorsDirectory) { $SensorsDirectory = (Resolve-Path -LiteralPath $SensorsDirectory).ProviderPath }
    if ($Arm64SensorsDirectory) { $Arm64SensorsDirectory = (Resolve-Path -LiteralPath $Arm64SensorsDirectory).ProviderPath }
    New-Item -ItemType Directory -Path $payload | Out-Null
    Copy-Item -LiteralPath (Join-Path $repo 'scripts') -Destination $payload -Recurse
    $tools = Join-Path $payload 'tools'
    New-Item -ItemType Directory -Path $tools | Out-Null
    . (Join-Path $PSScriptRoot 'tools-payload.ps1')
    if ($SensorsDirectory -or $Arm64SensorsDirectory) {
        $sensorPayload = Join-Path $tools 'sensors'
        New-Item -ItemType Directory -Path $sensorPayload | Out-Null
        Copy-Item -LiteralPath (Join-Path $repo 'tools/sensors/licenses') -Destination $sensorPayload -Recurse
    }
    if ($PresentMonExecutable -and (!$SensorsDirectory -or 'x64' -notin $Architecture)) {
        throw 'PresentMon requires an x64 build and -SensorsDirectory.'
    }
    Copy-Item -LiteralPath (Join-Path $repo '支持产品.psd1') -Destination $payload

    Push-Location -LiteralPath (Join-Path $repo 'frontend')
    try {
        $npmArgs = @('ci', '--no-audit', '--no-fund')
        if ($Offline) { $npmArgs += '--offline' }
        & npm.cmd @npmArgs
        if ($LASTEXITCODE -ne 0) { throw 'npm ci failed. Prepare the frontend dependency cache when building offline.' }
        & npm.cmd run build
        if ($LASTEXITCODE -ne 0) { throw 'Frontend build failed.' }
    }
    finally { Pop-Location }

    foreach ($arch in $Architecture) {
        $target = $targets[$arch]
        $archSensors = if ($arch -eq 'x64') { $SensorsDirectory } else { $Arm64SensorsDirectory }
        if ($archSensors) { Assert-SensorPayloadArchitecture -Directory $archSensors -Architecture $arch }
        $toolInputs = @{}
        if ($arch -eq 'x64') {
            if ($PresentMonExecutable) { $toolInputs['presentmon'] = $PresentMonExecutable }
            if ($archSensors) {
                $pawn = Join-Path $archSensors 'PawnIO_setup.exe'
                if (Test-Path -LiteralPath $pawn -PathType Leaf) { $toolInputs['pawnio-installer'] = $pawn }
            }
        }
        $archTools = Join-Path $workspace "tools-$arch"
        Copy-ToolsPayload -ToolsRoot (Join-Path $repo 'tools') -Target "win-$arch" -Destination $archTools -Inputs $toolInputs
        $runtime = Join-Path $runtimeRoot $arch
        $runtimeExe = Join-Path $runtime 'msedgewebview2.exe'
        if (-not (Test-Path -LiteralPath $runtimeExe -PathType Leaf)) {
            throw "Extract the fixed WebView2 runtime for $arch into $runtime."
        }
        Push-Location -LiteralPath $backend
        try {
            $cargoArgs = @('build', '--release', '--locked', '--features', 'desktop', '--target', $target, '--target-dir', $backendTarget)
            if ($Offline) { $cargoArgs += '--offline' }
            & cargo @cargoArgs
            if ($LASTEXITCODE -ne 0) { throw "Cargo build failed for $target ($LASTEXITCODE)." }
        }
        finally {
            Pop-Location
        }

        $binary = Join-Path $backendTarget "$target\release\adlink-maintenance-tool.exe"
        Copy-Item -LiteralPath $binary -Destination $payload -Force
        $name = 'AdlinkMaintenanceTool_v{0}_{1}.msi' -f $version, $arch
        $msi = Join-Path $workspace $name
        Push-Location -LiteralPath $workspace
        try {
            $wixArgs = @('build','-arch',$arch,'-d',"ProductVersion=$version",'-d',"Payload=$payload",'-d',"ToolsPayload=$archTools",'-bindpath',"WebView2=$runtime",'-pdbtype','none','-o',$msi)
            if ($toolInputs.ContainsKey('presentmon')) { $wixArgs += @('-d','IncludePresentMon=1') }
            if ($archSensors) {
                $wixArgs += @('-d',"Sensors=$archSensors")
                if ($toolInputs.ContainsKey('pawnio-installer')) {
                    $wixArgs += @('-d','IncludePawnIO=1')
                }
            }
            & $wixPath @wixArgs $source
            if ($LASTEXITCODE -ne 0) { throw "WiX build failed for $arch ($LASTEXITCODE)." }
        }
        finally {
            Pop-Location
        }
        Copy-Item -LiteralPath $msi -Destination $OutputDirectory -Force
        Get-Item -LiteralPath (Join-Path $OutputDirectory $name)
    }
}
finally {
    $resolved = (Resolve-Path -LiteralPath $workspace).ProviderPath
    if ($resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
