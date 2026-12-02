#Requires -Modules Pester

BeforeAll {
    $here = Split-Path -Parent $PSCommandPath
    $root = Split-Path -Parent (Split-Path -Parent $here)
    $script:ScriptPath = "$root\scripts\power\sleep-hibernate.ps1"
    $script:IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

Describe "sleep-hibernate.ps1 参数验证" {
    It "应该要求 Action 参数" {
        { & $script:ScriptPath } | Should -Throw
    }

    It "应该只接受 Enable 或 Disable" {
        { & $script:ScriptPath -Action "Invalid" } | Should -Throw
    }
}

Describe "sleep-hibernate.ps1 功能测试" {
    It "禁用睡眠和休眠应输出标准 JSON 且 success=true" -Skip:(-not $script:IsAdmin) {
        $result = & $script:ScriptPath -Action Disable 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
        $json   = $result | ConvertFrom-Json
        $json.success | Should -Be $true
        $json.data.settings_changed | Should -BeGreaterThan 0
    }

    It "启用睡眠和休眠应输出标准 JSON 且 success=true" -Skip:(-not $script:IsAdmin) {
        $result = & $script:ScriptPath -Action Enable 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
        $json   = $result | ConvertFrom-Json
        $json.success | Should -Be $true
    }

    It "输出必须包含 success/message/data/timestamp 字段" -Skip:(-not $script:IsAdmin) {
        $result = & $script:ScriptPath -Action Disable 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
        $json   = $result | ConvertFrom-Json
        $json.PSObject.Properties.Name | Should -Contain 'success'
        $json.PSObject.Properties.Name | Should -Contain 'message'
        $json.PSObject.Properties.Name | Should -Contain 'data'
        $json.PSObject.Properties.Name | Should -Contain 'timestamp'
    }
}
