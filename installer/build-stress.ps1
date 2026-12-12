#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$DotNet = 'dotnet.exe',
    [switch]$Offline,
    [string]$OutputDirectory
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if (!$OutputDirectory) { $OutputDirectory = Join-Path $repo 'backend\target\stress-win-x64' }
$project = Join-Path $repo 'tools\stress\AdlinkStress.csproj'
$publishArgs = @('publish', $project, '-c', 'Release', '-r', 'win-x64', '--self-contained', 'true',
    '-p:PublishSingleFile=true', '-p:IncludeNativeLibrariesForSelfExtract=true', '-o', $OutputDirectory)
if ($Offline) {
    $localSource = (New-Item -ItemType Directory -Path $OutputDirectory -Force).FullName
    $publishArgs += @('--source', $localSource, '-p:NuGetAudit=false')
}
& $DotNet @publishArgs
if ($LASTEXITCODE -ne 0) { throw "Stress controller publish failed ($LASTEXITCODE)." }
Get-Item -LiteralPath (Join-Path $OutputDirectory 'adlink-stress.exe')
