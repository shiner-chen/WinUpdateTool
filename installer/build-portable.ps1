#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$OutputDirectory,
    [switch]$SkipBuild,
    [switch]$Offline,
    [string]$SensorsDirectory,
    [string]$PresentMonExecutable,
    [string]$StressController,
    [string]$StressPluginDirectory,
    [string]$StressLicenseDirectory,
    [string]$WebView2Directory,
    [switch]$TrimWebView2Locales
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
$stressPreview = $StressController -or $StressPluginDirectory -or $StressLicenseDirectory
if ($stressPreview -and (!$StressController -or !$StressPluginDirectory -or !$StressLicenseDirectory)) {
    throw 'The stress preview requires -StressController, -StressPluginDirectory and -StressLicenseDirectory.'
}

if ($TrimWebView2Locales -and !$WebView2Directory) {
    throw '-TrimWebView2Locales requires -WebView2Directory.'
}
. (Join-Path $PSScriptRoot 'tools-payload.ps1')
if ($WebView2Directory) {
    $runtimeRoot = Get-Item -LiteralPath $WebView2Directory
    if (!$runtimeRoot.PSIsContainer) { throw 'WebView2 input must be an extracted runtime directory.' }
    Assert-PortableExecutableArchitecture -Executable (Join-Path $runtimeRoot.FullName 'msedgewebview2.exe') -Architecture 'x64'
    if (!(Test-Path -LiteralPath (Join-Path $runtimeRoot.FullName 'msedge.dll') -PathType Leaf)) {
        throw 'WebView2 runtime is missing msedge.dll.'
    }
    if ($TrimWebView2Locales) {
        $localeSource = Join-Path $runtimeRoot.FullName 'Locales'
        $localeNames = 'en-US', 'en-GB', 'zh-CN', 'zh-TW'
        foreach ($locale in $localeNames) {
            if (!(Test-Path -LiteralPath (Join-Path $localeSource "$locale.pak") -PathType Leaf)) {
                throw "Missing required WebView2 locale: $locale.pak"
            }
        }
    }
}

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
        $previousCargoBuildDir = $env:CARGO_BUILD_BUILD_DIR
        try {
            $env:CARGO_BUILD_BUILD_DIR = Join-Path $targetDirectory 'cargo-build'
            & cargo @cargoArgs
        } finally { $env:CARGO_BUILD_BUILD_DIR = $previousCargoBuildDir }
        if ($LASTEXITCODE -ne 0) { throw "Cargo build failed ($LASTEXITCODE)." }
    } finally { Pop-Location }
}

$executables = 'adlink-maintenance-tool.exe', 'adlinkctl.exe'
foreach ($file in $executables) {
    if (!(Test-Path -LiteralPath (Join-Path $release $file) -PathType Leaf)) {
        throw "Missing x64 release executable: $file. Run this script without -SkipBuild."
    }
}
foreach ($file in '支持产品.psd1', 'scripts\common\hardware-platform.ps1') {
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

    $toolInputs = @{}
    if ($SensorsDirectory) {
        $pawn = Join-Path $SensorsDirectory 'PawnIO_setup.exe'
        if (Test-Path -LiteralPath $pawn -PathType Leaf) { $toolInputs['pawnio-installer'] = $pawn }
    }
    if ($PresentMonExecutable) {
        if (!$SensorsDirectory) { throw 'PresentMon requires -SensorsDirectory.' }
        $toolInputs['presentmon'] = $PresentMonExecutable
    }
    $toolsTarget = Join-Path $payload 'tools'
    $validation = @()
    if ($stressPreview) {
        $validation = @('stresslab-engine', 'gpu-power-helper', 'memtest-vulkan')
        $toolInputs['stresslab-engine'] = Join-Path $StressPluginDirectory 'stresslab-engine.exe'
        $toolInputs['gpu-power-helper'] = Join-Path $StressPluginDirectory 'gpu_power_helper.exe'
        $toolInputs['memtest-vulkan'] = Join-Path $StressPluginDirectory 'memtest_vulkan_v0.5.0.exe'
    }
    Copy-ToolsPayload -ToolsRoot (Join-Path $repo 'tools') -Target 'win-x64' -Destination $toolsTarget -Inputs $toolInputs -ValidationComponents $validation
    if ($stressPreview) {
        Assert-PortableExecutableArchitecture -Executable $StressController -Architecture 'x64'
        $stressTarget = Join-Path $toolsTarget 'stress'
        New-Item -ItemType Directory -Path $stressTarget | Out-Null
        Copy-Item -LiteralPath $StressController -Destination (Join-Path $stressTarget 'adlink-stress.exe')
        foreach ($notice in 'LICENSE', 'THIRD_PARTY_LICENSES') {
            Copy-Item -LiteralPath (Join-Path $StressLicenseDirectory $notice) -Destination (Join-Path $toolsTarget 'stresslab')
        }
    }
    if ($SensorsDirectory) {
        Assert-SensorPayloadArchitecture -Directory $SensorsDirectory -Architecture 'x64'
        $sensorTarget = Join-Path $toolsTarget 'sensors'
        New-Item -ItemType Directory -Path $sensorTarget -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $repo 'tools/sensors/licenses') -Destination $sensorTarget -Recurse
        Copy-Item -LiteralPath (Join-Path $SensorsDirectory 'adlink-sensors.exe') -Destination $sensorTarget
    }
    if ($WebView2Directory) {
        $runtimeTarget = Join-Path $payload 'WebView2'
        New-Item -ItemType Directory -Path $runtimeTarget | Out-Null
        $runtimeItems = Get-ChildItem -LiteralPath $runtimeRoot.FullName -Force
        if ($TrimWebView2Locales) {
            $runtimeItems | Where-Object Name -ne 'Locales' | Copy-Item -Destination $runtimeTarget -Recurse -Force
            $localeTarget = Join-Path $runtimeTarget 'Locales'
            New-Item -ItemType Directory -Path $localeTarget | Out-Null
            $keep = @($localeNames | ForEach-Object { "$_.pak"; "copilot_overlay_strings_$_.pak" })
            Get-ChildItem -LiteralPath $localeSource -Force | Where-Object {
                $_.PSIsContainer -or $_.Extension -ne '.pak' -or $_.Name -in $keep
            } | Copy-Item -Destination $localeTarget -Recurse -Force
        } else {
            $runtimeItems | Copy-Item -Destination $runtimeTarget -Recurse -Force
        }
    }

    $instructions = @'
ADLINK 工控机维护工具 Windows x64 便携版

请完整解压 ZIP，然后双击 adlink-maintenance-tool.exe。
修改系统设置、安装补丁或驱动时，请按需使用管理员身份运行。
命令行用法请运行 adlinkctl.exe --help。

程序启动时会校验 ADLINK 硬件平台。请保留支持产品.psd1、scripts 和 tools 目录。
'@
    if ($WebView2Directory) {
        $instructions += "`r`n`r`n本包随附 x64 版 WebView2。请保留与程序同级的 WebView2 目录。"
        if ($TrimWebView2Locales) {
            $instructions += "`r`n内置运行时的语言资源为简体中文、繁体中文、英语（美国）和英语（英国）。"
        }
        $instructions += @'

在 Windows 10 上首次启动前，请在解压目录运行以下命令，为内置运行时授予读取和执行权限。
icacls .\WebView2 /grant "*S-1-15-2-2:(OI)(CI)(RX)" "*S-1-15-2-1:(OI)(CI)(RX)"
'@
    } else {
        $instructions += @'


本包使用目标机上已安装的 Microsoft Edge WebView2 Runtime。若缺少运行时，请先从微软官网安装 Evergreen WebView2 Runtime。
https://developer.microsoft.com/microsoft-edge/webview2/
'@
    }

    if ($stressPreview) {
        $instructions += "`r`n`r`n压力测试验证版包含 CPU、缓存、内存、系统盘、整机功耗及单 GPU 的 Vulkan 和显存测试。页面可查看运行历史并下载 HTML、TXT 和 JSON 报告。`r`n"
    }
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
