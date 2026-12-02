#Requires -Modules Pester

BeforeAll {
    $here = Split-Path -Parent $PSCommandPath
    $root = Split-Path -Parent (Split-Path -Parent $here)
    $script:ScriptPath = "$root\scripts\power\rollback.ps1"
    $script:IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

Describe "rollback.ps1 功能测试" {
    It "回滚电源设置应输出标准 JSON 且 success=true" -Skip:(-not $script:IsAdmin) {
        $result = & $script:ScriptPath 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
        $json   = $result | ConvertFrom-Json
        $json.success | Should -Be $true
    }

    It "data 包含各子操作结果字段" -Skip:(-not $script:IsAdmin) {
        $result = & $script:ScriptPath 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
        $json   = $result | ConvertFrom-Json
        $json.data.PSObject.Properties.Name | Should -Contain 'usb_suspend'
        $json.data.PSObject.Properties.Name | Should -Contain 'usb_redirect'
        $json.data.PSObject.Properties.Name | Should -Contain 'sleep'
        $json.data.PSObject.Properties.Name | Should -Contain 'power_plan'
    }

    It "输出必须包含 success/message/data/timestamp 字段" -Skip:(-not $script:IsAdmin) {
        $result = & $script:ScriptPath 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
        $json   = $result | ConvertFrom-Json
        $json.PSObject.Properties.Name | Should -Contain 'success'
        $json.PSObject.Properties.Name | Should -Contain 'message'
        $json.PSObject.Properties.Name | Should -Contain 'data'
        $json.PSObject.Properties.Name | Should -Contain 'timestamp'
    }
}
