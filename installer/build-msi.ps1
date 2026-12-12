#Requires -Version 5.1
[CmdletBinding(DefaultParameterSetName='RuntimeRoot')]
param(
    [ValidateSet('arm64', 'x64')]
    [string[]]$Architecture = @('arm64', 'x64'),
    [string]$Wix = 'wix.exe',
    [Parameter(Mandatory=$true, ParameterSetName='RuntimeRoot')]
    [string]$WebView2Root,
    [Parameter(Mandatory=$true, ParameterSetName='RuntimeDirectory')]
    [string]$WebView2Directory,
    [string]$OutputDirectory = (Join-Path $PSScriptRoot '..\dist'),
    [switch]$Offline,
    [string]$SensorsDirectory,
    [string]$Arm64SensorsDirectory,
    [switch]$SkipBuild,
    [switch]$IncludeCli,
    [string]$StressController,
    [string]$PresentMonExecutable
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$wixPath = (Get-Command $Wix -CommandType Application).Source
if ($WebView2Directory) {
    if ($Architecture.Count -ne 1) { throw '-WebView2Directory requires a single -Architecture.' }
    $WebView2Directory = (Resolve-Path -LiteralPath $WebView2Directory).ProviderPath
} else {
    $runtimeRoot = (Resolve-Path -LiteralPath $WebView2Root).ProviderPath
}
$repo = Split-Path -Parent $PSScriptRoot
$backend = Join-Path $repo 'backend'
$manifest = Get-Content -LiteralPath (Join-Path $backend 'Cargo.toml') -Raw
$version = [regex]::Match($manifest, '(?m)^version\s*=\s*"(\d+\.\d+\.\d+)"').Groups[1].Value
if (-not $version) { throw 'Cargo.toml must define a three-part MSI product version.' }
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
$workspace = Join-Path $tempRoot ('adlink-msi-' + [guid]::NewGuid().ToString('N'))
$targets = @{ arm64 = 'aarch64-pc-windows-msvc'; x64 = 'x86_64-pc-windows-msvc' }
$backendTarget = if ($SkipBuild) { Join-Path $backend 'target' } else { Join-Path $workspace 'target' }
if ($StressController -and 'x64' -notin $Architecture) { throw '-StressController requires an x64 MSI.' }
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

    if (!$SkipBuild) {
        Push-Location -LiteralPath (Join-Path $repo 'frontend')
        try {
            $npmArgs = @('ci', '--no-audit', '--no-fund')
            if ($Offline) { $npmArgs += '--offline' }
            & npm.cmd @npmArgs | Out-Host
            if ($LASTEXITCODE -ne 0) { throw 'npm ci failed. Prepare the frontend dependency cache when building offline.' }
            & npm.cmd run build -- --configLoader runner | Out-Host
            if ($LASTEXITCODE -ne 0) { throw 'Frontend build failed.' }
        }
        finally { Pop-Location }
    }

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
        $toolsRoot = Join-Path $repo 'tools'
        $includeStress = $arch -eq 'x64' -and $StressController
        if ($includeStress) {
            Copy-StressToolsPayload -ToolsRoot $toolsRoot -Destination $archTools -Inputs $toolInputs -Controller $StressController
        } else {
            Copy-ToolsPayload -ToolsRoot $toolsRoot -Target "win-$arch" -Destination $archTools -Inputs $toolInputs
        }
        $runtime = if ($WebView2Directory) { $WebView2Directory } else { Join-Path $runtimeRoot $arch }
        Assert-WebView2Payload -Directory $runtime -Architecture $arch
        if (!$SkipBuild) {
            Push-Location -LiteralPath $backend
            try {
                $features = if ($IncludeCli) { 'desktop,cli' } else { 'desktop' }
                $cargoArgs = @('build', '--release', '--locked', '--features', $features, '--target', $target, '--target-dir', $backendTarget)
                if ($Offline) { $cargoArgs += '--offline' }
                & cargo @cargoArgs | Out-Host
                if ($LASTEXITCODE -ne 0) { throw "Cargo build failed for $target ($LASTEXITCODE)." }
            } finally { Pop-Location }
        }

        $release = Join-Path $backendTarget "$target\release"
        $executables = @('adlink-maintenance-tool.exe')
        if ($IncludeCli) { $executables += 'adlinkctl.exe' }
        foreach ($file in $executables) {
            $binary = Join-Path $release $file
            Assert-PortableExecutableArchitecture -Executable $binary -Architecture $arch
            Copy-Item -LiteralPath $binary -Destination $payload -Force
        }
        $name = 'AdlinkMaintenanceTool_v{0}_{1}.msi' -f $version, $arch
        $msi = Join-Path $workspace $name
        Push-Location -LiteralPath $workspace
        try {
            $wixArgs = @('build','-arch',$arch,'-d',"ProductVersion=$version",'-d',"Payload=$payload",'-d',"ToolsPayload=$archTools",'-bindpath',"WebView2=$runtime",'-pdbtype','none','-o',$msi)
            if ($IncludeCli) { $wixArgs += @('-d','IncludeCli=1') }
            if ($includeStress) { $wixArgs += @('-d','IncludeStress=1') }
            if ($toolInputs.ContainsKey('presentmon')) { $wixArgs += @('-d','IncludePresentMon=1') }
            if ($archSensors) {
                $wixArgs += @('-d',"Sensors=$archSensors")
                if ($toolInputs.ContainsKey('pawnio-installer')) {
                    $wixArgs += @('-d','IncludePawnIO=1')
                }
            }
            & $wixPath @wixArgs $source | Out-Host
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
