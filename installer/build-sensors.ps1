#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$DotNet = 'dotnet.exe',
    [string]$PawnIoInstaller,
    [ValidateSet('x64', 'arm64')][string]$Architecture = 'x64',
    [string]$OutputDirectory
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if (!$OutputDirectory) { $OutputDirectory = Join-Path $repo "backend\target\health-sensors-$Architecture" }
$expected = '1F519A22E47187F70A1379A48CA604981C4FCF694F4E65B734AAA74A9FBA3032'
if ($PawnIoInstaller -and $Architecture -ne 'x64') { throw 'PawnIO packaging is currently supported only for x64.' }
if ($PawnIoInstaller -and ((Get-FileHash -LiteralPath $PawnIoInstaller -Algorithm SHA256).Hash -ne $expected -or (Get-AuthenticodeSignature -LiteralPath $PawnIoInstaller).Status -ne 'Valid')) {
    throw 'The sensor package requires the signed PawnIO 2.2.0 release installer.'
}
$project = Join-Path $repo 'tools\sensors\AdlinkSensors.csproj'
& $DotNet publish $project -c Release -r "win-$Architecture" --self-contained true -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true -o $OutputDirectory
if ($LASTEXITCODE) { throw "Sensor publish failed ($LASTEXITCODE)." }
if ($PawnIoInstaller) {
    Copy-Item -LiteralPath $PawnIoInstaller -Destination (Join-Path $OutputDirectory 'PawnIO_setup.exe') -Force
}
Get-Item -LiteralPath (Join-Path $OutputDirectory 'adlink-sensors.exe')
