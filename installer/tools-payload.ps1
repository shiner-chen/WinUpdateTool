function Copy-ToolsPayload {
    param(
        [Parameter(Mandatory = $true)][string]$ToolsRoot,
        [Parameter(Mandatory = $true)][string]$Target,
        [Parameter(Mandatory = $true)][string]$Destination,
        [hashtable]$Inputs = @{},
        [string[]]$ValidationComponents = @()
    )

    $manifest = Get-Content -LiteralPath (Join-Path $ToolsRoot 'manifest.json') -Raw | ConvertFrom-Json
    if ($manifest.version -ne 1) { throw 'Unsupported tools manifest version.' }
    if (Test-Path -LiteralPath $Destination) { throw "Tools staging directory already exists: $Destination" }

    $selected = [Collections.Generic.List[object]]::new()
    $files = @{}
    $usedInputs = @{}
    foreach ($component in $manifest.components) {
        $matchesForTarget = @($component.artifacts | Where-Object { $Target -cin $_.package_targets })
        if ($matchesForTarget.Count -gt 1) { throw "Multiple artifacts for $($component.id) on $Target." }
        if (!$matchesForTarget.Count) { continue }
        $artifact = $matchesForTarget[0]
        if ($artifact.distribution -eq 'validation') {
            if ($component.id -cnotin $ValidationComponents) { continue }
        } elseif ($artifact.distribution -notin 'required','optional') {
            throw "Invalid distribution for $($component.id)."
        }
        if ($artifact.distribution -eq 'optional' -and !$Inputs.ContainsKey($component.id)) { continue }
        foreach ($file in $artifact.files) {
            $relative = $file.path
            if ($relative -notmatch '\A[A-Za-z0-9_-][A-Za-z0-9_.-]*(/[A-Za-z0-9_-][A-Za-z0-9_.-]*)*\z' -or
                $relative -match '\.(?:/|$)' -or $relative -eq 'manifest.json') {
                throw "Invalid tool path for $($component.id): $relative"
            }
            if ($files.ContainsKey($relative)) { throw "Duplicate tool file: $relative" }
            $source = Join-Path $ToolsRoot $relative
            if ($file.PSObject.Properties['input'] -and $file.input -and $Inputs.ContainsKey($component.id)) {
                $source = $Inputs[$component.id]
                $usedInputs[$component.id] = $true
            }
            if (!$source -or !(Test-Path -LiteralPath $source -PathType Leaf)) { throw "Missing tool file: $relative" }
            if ((Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash -ne $file.sha256) {
                throw "SHA-256 mismatch for $relative."
            }
            $files[$relative] = $source
        }
        if ($artifact.entrypoint -cnotin @($artifact.files.path)) { throw "Missing entrypoint for $($component.id)." }
        $selected.Add(@{ id = $component.id; capabilities = $component.capabilities; artifacts = @($artifact) })
    }
    foreach ($inputId in $Inputs.Keys) {
        if (!$usedInputs.ContainsKey($inputId)) { throw "Tool input $inputId is unavailable for $Target." }
    }

    New-Item -ItemType Directory -Path $Destination | Out-Null
    foreach ($relative in $files.Keys) {
        $output = Join-Path $Destination $relative
        New-Item -ItemType Directory -Path (Split-Path -Parent $output) -Force | Out-Null
        Copy-Item -LiteralPath $files[$relative] -Destination $output
    }
    $packageManifest = @{ version = 1; target = $Target; components = $selected.ToArray() } | ConvertTo-Json -Depth 10
    [IO.File]::WriteAllText((Join-Path $Destination 'manifest.json'), $packageManifest + "`n", [Text.UTF8Encoding]::new($false))
}

function Assert-SensorPayloadArchitecture {
    param([string]$Directory, [ValidateSet('x64','arm64')][string]$Architecture)

    Assert-PortableExecutableArchitecture -Executable (Join-Path $Directory 'adlink-sensors.exe') -Architecture $Architecture
}

function Assert-PortableExecutableArchitecture {
    param([string]$Executable, [ValidateSet('x64','arm64')][string]$Architecture)

    $expected = if ($Architecture -eq 'x64') { 0x8664 } else { 0xAA64 }
    $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($executable))
    try {
        if ($reader.BaseStream.Length -lt 64 -or $reader.ReadUInt16() -ne 0x5A4D) {
            throw "Invalid portable executable: $executable"
        }
        $reader.BaseStream.Position = 60
        $offset = $reader.ReadInt32()
        if ($offset -lt 64 -or $offset -gt ($reader.BaseStream.Length - 6)) {
            throw "Invalid portable executable: $executable"
        }
        $reader.BaseStream.Position = $offset
        if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne $expected) {
            throw "Expected a Windows $Architecture executable: $executable"
        }
    } finally { $reader.Dispose() }
}

function Copy-StressToolsPayload {
    param(
        [string]$ToolsRoot,
        [string]$Destination,
        [hashtable]$Inputs,
        [string]$Controller,
        [string]$PluginDirectory,
        [string]$LicenseDirectory
    )

    $components = 'stresslab-engine', 'gpu-power-helper', 'memtest-vulkan'
    Assert-PortableExecutableArchitecture -Executable $Controller -Architecture x64
    if ($PluginDirectory) {
        $Inputs['stresslab-engine'] = Join-Path $PluginDirectory 'stresslab-engine.exe'
        $Inputs['gpu-power-helper'] = Join-Path $PluginDirectory 'gpu_power_helper.exe'
        $Inputs['memtest-vulkan'] = Join-Path $PluginDirectory 'memtest_vulkan_v0.5.0.exe'
    }
    if ($LicenseDirectory) {
        foreach ($notice in 'LICENSE', 'THIRD_PARTY_LICENSES') {
            $provided = Get-FileHash -LiteralPath (Join-Path $LicenseDirectory $notice)
            $vendored = Get-FileHash -LiteralPath (Join-Path $ToolsRoot "stresslab/$notice")
            if ($provided.Hash -ne $vendored.Hash) { throw "Unexpected StressLab license file: $($provided.Path)" }
        }
    }
    Copy-ToolsPayload -ToolsRoot $ToolsRoot -Target win-x64 -Destination $Destination -Inputs $Inputs -ValidationComponents $components
    $stressDirectory = New-Item -ItemType Directory -Path (Join-Path $Destination 'stress')
    Copy-Item -LiteralPath $Controller -Destination (Join-Path $stressDirectory.FullName 'adlink-stress.exe')
}

function Assert-WebView2Payload {
    param([string]$Directory, [ValidateSet('x64','arm64')][string]$Architecture)

    if (!(Test-Path -LiteralPath (Join-Path $Directory 'msedge.dll') -PathType Leaf)) {
        throw "WebView2 runtime is missing msedge.dll in $Directory. Extract the Fixed Version CAB for $Architecture."
    }
    Assert-PortableExecutableArchitecture -Executable (Join-Path $Directory 'msedgewebview2.exe') -Architecture $Architecture
}
