#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$WebView2Directory,
    [string]$WebView2Cab,
    [string]$OutputDirectory,
    [string]$Wix = 'wix.exe',
    [string]$PawnIoInstaller,
    [switch]$Offline
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if (!$OutputDirectory) { $OutputDirectory = Join-Path $repo 'dist' }
if ($WebView2Cab -and $WebView2Directory) { throw 'Choose either -WebView2Cab or -WebView2Directory.' }
if (!$WebView2Directory -and !$WebView2Cab) { $WebView2Directory = Join-Path $repo 'build-deps\WebView2\x64' }

foreach ($command in 'npm.cmd', 'cargo.exe', 'dotnet.exe', $Wix) {
    if (!(Get-Command $command -CommandType Application -ErrorAction SilentlyContinue)) {
        throw "Build tool not found: $command. See README.md for the Windows build prerequisites."
    }
}
. (Join-Path $PSScriptRoot 'tools-payload.ps1')
$output = New-Item -ItemType Directory -Path $OutputDirectory -Force
$tempRoot = (Get-Item -LiteralPath ([IO.Path]::GetTempPath())).FullName
$workspace = New-Item -ItemType Directory -Path (Join-Path $tempRoot ('adlink-release-' + [guid]::NewGuid().ToString('N')))
try {
    if ($WebView2Cab) {
        $cab = (Resolve-Path -LiteralPath $WebView2Cab).ProviderPath
        $extracted = New-Item -ItemType Directory -Path (Join-Path $workspace.FullName 'webview2')
        & expand.exe $cab '-F:*' $extracted.FullName | Out-Host
        if ($LASTEXITCODE -ne 0) { throw "WebView2 CAB extraction failed ($LASTEXITCODE)." }
        $runtimeEntries = @(Get-ChildItem -LiteralPath $extracted.FullName -Recurse -File -Filter 'msedgewebview2.exe')
        if ($runtimeEntries.Count -ne 1) { throw 'Expected one Fixed Version WebView2 runtime in the CAB.' }
        $WebView2Directory = $runtimeEntries[0].DirectoryName
    }
    Assert-WebView2Payload -Directory $WebView2Directory -Architecture x64
    $WebView2Directory = (Resolve-Path -LiteralPath $WebView2Directory).ProviderPath

    $sensors = Join-Path $workspace.FullName 'sensors'
    $stress = Join-Path $workspace.FullName 'stress'
    $presentMon = Join-Path $repo 'tools\presentmon\PresentMon.exe'
    Write-Host 'Publishing the x64 sensor and stress helpers...'
    & (Join-Path $PSScriptRoot 'build-sensors.ps1') -OutputDirectory $sensors -PawnIoInstaller $PawnIoInstaller -Offline:$Offline | Out-Host
    & (Join-Path $PSScriptRoot 'build-stress.ps1') -OutputDirectory $stress -Offline:$Offline | Out-Host

    $packageArgs = @{
        OutputDirectory = $workspace.FullName
        WebView2Directory = $WebView2Directory
        SensorsDirectory = $sensors
        StressController = (Join-Path $stress 'adlink-stress.exe')
        PresentMonExecutable = $presentMon
        Offline = $Offline
    }
    Write-Host 'Building the desktop app and CLI, then creating the Portable ZIP...'
    $portable = & (Join-Path $PSScriptRoot 'build-portable.ps1') @packageArgs
    Write-Host 'Creating the x64 MSI from the same build...'
    $msi = & (Join-Path $PSScriptRoot 'build-msi.ps1') @packageArgs -Architecture x64 -Wix $Wix -IncludeCli -SkipBuild
    foreach ($artifact in $portable, $msi) {
        $destination = Join-Path $output.FullName $artifact.Name
        $pending = Join-Path $output.FullName ([guid]::NewGuid().ToString('N') + '.tmp')
        try {
            [IO.File]::Copy($artifact.FullName, $pending)
            if ([IO.File]::Exists($destination)) {
                [IO.File]::Replace($pending, $destination, [NullString]::Value)
            } else {
                [IO.File]::Move($pending, $destination)
            }
        } finally {
            [IO.File]::Delete($pending)
        }
        Get-Item -LiteralPath $destination
    }
} finally {
    $staging = Get-Item -LiteralPath $workspace.FullName
    if ($staging.FullName -eq $workspace.FullName -and (Split-Path -Parent $staging.FullName) -eq $tempRoot -and
        !$staging.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
        Remove-Item -LiteralPath $staging.FullName -Recurse -Force
    }
}
