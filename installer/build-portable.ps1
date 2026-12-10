#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$OutputDirectory,
    [switch]$SkipBuild,
    [switch]$Offline,
    [string]$SensorsDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
if (!$OutputDirectory) { $OutputDirectory = Join-Path $repo 'dist' }
$backend = Join-Path $repo 'backend'
$target = 'x86_64-pc-windows-msvc'
$targetDirectory = Join-Path $backend 'target'
$release = Join-Path $targetDirectory "$target\release"
$name = 'AdlinkMaintenanceTool-Portable-x64.zip'

if (!$SkipBuild) {
    Push-Location -LiteralPath (Join-Path $repo 'frontend')
    try {
        $npmArgs = @('ci', '--no-audit', '--no-fund')
        if ($Offline) { $npmArgs += '--offline' }
        & npm.cmd @npmArgs
        if ($LASTEXITCODE -ne 0) { throw "npm ci failed ($LASTEXITCODE)." }
        & npm.cmd run build -- --configLoader runner
        if ($LASTEXITCODE -ne 0) { throw "Frontend build failed ($LASTEXITCODE)." }
    } finally { Pop-Location }

    Push-Location -LiteralPath $backend
    try {
        $cargoArgs = @('build', '--release', '--locked', '--features', 'desktop,cli', '--target', $target, '--target-dir', $targetDirectory)
        if ($Offline) { $cargoArgs += '--offline' }
        & cargo @cargoArgs
        if ($LASTEXITCODE -ne 0) { throw "Cargo build failed ($LASTEXITCODE)." }
    } finally { Pop-Location }
}

$executables = 'adlink-maintenance-tool.exe', 'adlinkctl.exe'
foreach ($file in $executables) {
    if (!(Test-Path -LiteralPath (Join-Path $release $file) -PathType Leaf)) {
        throw "Missing x64 release executable: $file. Run this script without -SkipBuild."
    }
}
foreach ($file in '支持产品.psd1', 'scripts\common\hardware-platform.ps1', 'tools\smartmontools\smartctl.exe', 'tools\smartmontools\drivedb.h') {
    if (!(Test-Path -LiteralPath (Join-Path $repo $file) -PathType Leaf)) {
        throw "Missing portable package file: $file."
    }
}

$output = New-Item -ItemType Directory -Path $OutputDirectory -Force
$workspace = Join-Path $output.FullName ('adlink-portable-' + [guid]::NewGuid().ToString('N'))
$payload = Join-Path $workspace 'payload'
New-Item -ItemType Directory -Path $payload | Out-Null
try {
    foreach ($file in $executables) {
        Copy-Item -LiteralPath (Join-Path $release $file) -Destination $payload
    }
    foreach ($item in 'scripts', '支持产品.psd1') {
        Copy-Item -LiteralPath (Join-Path $repo $item) -Destination $payload -Recurse
    }

    $toolsTarget = Join-Path $payload 'tools'
    New-Item -ItemType Directory -Path $toolsTarget | Out-Null
    Copy-Item -LiteralPath (Join-Path $repo 'tools/smartmontools') -Destination $toolsTarget -Recurse
    if ($SensorsDirectory) {
        $sensorTarget = Join-Path $payload 'tools/sensors'
        New-Item -ItemType Directory -Path $sensorTarget | Out-Null
        Copy-Item -LiteralPath (Join-Path $repo 'tools/sensors/licenses') -Destination $sensorTarget -Recurse
        Copy-Item -LiteralPath (Join-Path $SensorsDirectory 'adlink-sensors.exe') -Destination $sensorTarget
        $pawn = Join-Path $SensorsDirectory 'PawnIO_setup.exe'
        if (Test-Path -LiteralPath $pawn -PathType Leaf) {
            Copy-Item -LiteralPath $pawn -Destination $sensorTarget
        }
    }
    $instructions = @'
ADLINK 工控机维护工具 Windows x64 便携版

请完整解压 ZIP，然后双击 adlink-maintenance-tool.exe。
修改系统设置、安装补丁或驱动时，请按需使用管理员身份运行。
命令行用法请运行 adlinkctl.exe --help。

本包使用目标机上已安装的 Microsoft Edge WebView2 Runtime。若缺少运行时，请先从微软官网安装 Evergreen WebView2 Runtime。
https://developer.microsoft.com/microsoft-edge/webview2/

程序启动时会校验 ADLINK 硬件平台。请保留支持产品.psd1、scripts 和 tools 目录。
'@
    Set-Content -LiteralPath (Join-Path $payload '使用说明.txt') -Value $instructions -Encoding UTF8

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = Join-Path $workspace $name
    $destination = Join-Path $output.FullName $name
    [IO.Compression.ZipFile]::CreateFromDirectory($payload, $archive, [IO.Compression.CompressionLevel]::Optimal, $false, [Text.Encoding]::UTF8)
    if ([IO.File]::Exists($destination)) {
        [IO.File]::Replace($archive, $destination, [NullString]::Value)
    } else {
        [IO.File]::Move($archive, $destination)
    }
    Get-Item -LiteralPath $destination
} finally {
    $staging = Get-Item -LiteralPath $workspace
    if ($staging.FullName -eq $workspace -and !$staging.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
        Remove-Item -LiteralPath $staging.FullName -Recurse -Force
    }
}
