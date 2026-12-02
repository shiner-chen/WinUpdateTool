#Requires -Modules Pester

BeforeAll {
    $here = Split-Path -Parent $PSCommandPath
    $root = Split-Path -Parent (Split-Path -Parent $here)
    $script:ScriptPath = "$root\scripts\power\query-status.ps1"
}

Describe "query-status.ps1 功能测试" {
    It "不需要参数，直接运行" {
        # query-status.ps1 不要求管理员权限，可直接运行
        { & $script:ScriptPath } | Should -Not -Throw
    }

    It "输出合法 JSON" {
        $result = & $script:ScriptPath 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
        { $result | ConvertFrom-Json } | Should -Not -Throw
    }

    It "JSON 包含 success=true" {
        $result = & $script:ScriptPath 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
        $json   = $result | ConvertFrom-Json
        $json.success | Should -Be $true
    }

    It "data 包含 power_plan 字段" {
        $result = & $script:ScriptPath 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
        $json   = $result | ConvertFrom-Json
        $json.data.PSObject.Properties.Name | Should -Contain 'power_plan'
    }

    It "data 包含 usb_selective_suspend 字段" {
        $result = & $script:ScriptPath 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
        $json   = $result | ConvertFrom-Json
        $json.data.PSObject.Properties.Name | Should -Contain 'usb_selective_suspend'
    }

    It "data 包含 sleep 字段" {
        $result = & $script:ScriptPath 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
        $json   = $result | ConvertFrom-Json
        $json.data.PSObject.Properties.Name | Should -Contain 'sleep'
    }
}
