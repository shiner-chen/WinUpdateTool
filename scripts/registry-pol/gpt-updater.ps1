#Requires -Version 5.1
<#
.SYNOPSIS
    gpt.ini 更新模块
.DESCRIPTION
    模拟 gpedit 保存行为：递增计算机策略版本号，登记所需的 CSE GUID。
    否则 gpupdate 不会调用对应的客户端扩展（如 RemoteFX USB 重定向 CSE）。
.NOTES
    独立可重用模块
#>

function Update-GptIni {
    <#
    .SYNOPSIS
        更新 gpt.ini 版本号和 CSE 列表
    .PARAMETER CseGuids
        需要登记的 CSE GUID 列表（方括号格式，如 '{xxx-...}'）
    .PARAMETER GptFile
        gpt.ini 文件路径，默认系统路径
    .EXAMPLE
        Update-GptIni -CseGuids @('{4BCD6CDE-777B-48B6-9804-43568E23545D}')
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$false)]
        [string[]]$CseGuids = @(),

        [Parameter(Mandatory=$false)]
        [string]$GptFile = "$env:SystemRoot\System32\GroupPolicy\gpt.ini"
    )

    $toolGuid = '{D02B1F72-3407-48AE-BA88-E8213C6761F1}'   # 管理模板(计算机) 管理单元
    # 注册表 CSE 必须存在；再加上调用方传入的额外 CSE
    $allCse   = @('{35378EAC-683F-11D2-A89A-00C04FBBCFA2}') + $CseGuids

    $lines = if (Test-Path $GptFile) { @(Get-Content $GptFile) } else { @('[General]') }

    # 解析现有 gPCMachineExtensionNames → 哈希表 CSE -> 工具GUID 列表
    $extMap  = @{}
    $extLine = $lines | Where-Object { $_ -match '^\s*gPCMachineExtensionNames\s*=' } | Select-Object -First 1
    if ($extLine) {
        foreach ($m in [regex]::Matches(($extLine -split '=',2)[1], '\[([^\]]*)\]')) {
            $guids = [regex]::Matches($m.Groups[1].Value, '\{[0-9A-Fa-f\-]{36}\}') |
                     ForEach-Object { $_.Value.ToUpper() }
            if ($guids) { $extMap[$guids[0]] = @($guids | Select-Object -Skip 1) }
        }
    }

    foreach ($cse in $allCse) {
        $cse = $cse.ToUpper()
        if (-not $extMap.ContainsKey($cse)) { $extMap[$cse] = @() }
        if ($extMap[$cse] -notcontains $toolGuid) {
            $extMap[$cse] = @($extMap[$cse]) + $toolGuid
        }
    }

    $extStr = ($extMap.Keys | Sort-Object | ForEach-Object {
        '[' + $_ + ((@($extMap[$_]) | Sort-Object) -join '') + ']'
    }) -join ''

    # 递增计算机版本（低 16 位），保留用户版本（高 16 位）
    $verLine = $lines | Where-Object { $_ -match '^\s*Version\s*=' } | Select-Object -First 1
    $ver = [uint32]0
    if ($verLine) {
        [uint32]::TryParse((($verLine -split '=',2)[1]).Trim(), [ref]$ver) | Out-Null
    }
    $machine = (($ver -band 0xFFFF) + 1) -band 0xFFFF
    $newVer  = ($ver -band 0xFFFF0000) -bor $machine

    $out  = @('[General]', "gPCMachineExtensionNames=$extStr", "Version=$newVer")
    $out += $lines | Where-Object {
        $_ -notmatch '^\s*(\[General\]|gPCMachineExtensionNames\s*=|Version\s*=)' -and
        $_.Trim() -ne ''
    }

    # 确保目录存在
    $gptDir = Split-Path -Parent $GptFile
    if ($gptDir -and -not (Test-Path $gptDir)) {
        New-Item -Path $gptDir -ItemType Directory -Force | Out-Null
    }

    [System.IO.File]::WriteAllLines($GptFile, [string[]]$out, [System.Text.Encoding]::ASCII)
}

# dot-source 加载时无需 Export-ModuleMember
