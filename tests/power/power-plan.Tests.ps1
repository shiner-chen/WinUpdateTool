#Requires -Modules Pester

BeforeAll {
    $here = Split-Path -Parent $PSCommandPath
    $root = Split-Path -Parent (Split-Path -Parent $here)
    $script:ScriptPath = "$root\scripts\power\power-plan.ps1"
    $script:IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

Describe "power-plan.ps1 参数验证" {
    It "应该要求 Mode 参数" {
        { & $script:ScriptPath } | Should -Throw
    }

    It "应该只接受 high_performance / balanced / power_saver" {
        { & $script:ScriptPath -Mode "invalid_mode" } | Should -Throw
    }
}

Describe "power-plan.ps1 功能测试" {
    It "切换到高性能模式应输出标准 JSON 且 success=true" -Skip:(-not $script:IsAdmin) {
        $result = & $script:ScriptPath -Mode high_performance 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
        $json   = $result | ConvertFrom-Json
        $json.success        | Should -Be $true
        $json.data.mode      | Should -Be 'high_performance'
    }

    It "切换到平衡模式应输出标准 JSON 且 success=true" -Skip:(-not $script:IsAdmin) {
        $result = & $script:ScriptPath -Mode balanced 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
        $json   = $result | ConvertFrom-Json
        $json.success   | Should -Be $true
        $json.data.mode | Should -Be 'balanced'
    }

    It "切换到节能模式应输出标准 JSON 且 success=true" -Skip:(-not $script:IsAdmin) {
        $result = & $script:ScriptPath -Mode power_saver 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
        $json   = $result | ConvertFrom-Json
        $json.success   | Should -Be $true
        $json.data.mode | Should -Be 'power_saver'
    }

    It "输出必须包含 success/message/data/timestamp 字段" -Skip:(-not $script:IsAdmin) {
        $result = & $script:ScriptPath -Mode balanced 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
        $json   = $result | ConvertFrom-Json
        $json.PSObject.Properties.Name | Should -Contain 'success'
        $json.PSObject.Properties.Name | Should -Contain 'message'
        $json.PSObject.Properties.Name | Should -Contain 'data'
        $json.PSObject.Properties.Name | Should -Contain 'timestamp'
    }
}
