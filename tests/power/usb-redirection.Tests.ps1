#Requires -Modules Pester

BeforeAll {
    $here = Split-Path -Parent $PSCommandPath
    $root = Split-Path -Parent (Split-Path -Parent $here)
    $script:ScriptPath = "$root\scripts\power\usb-redirection.ps1"
    $script:IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

Describe "usb-redirection.ps1 参数验证" {
    It "应该要求 Action 参数" {
        { & $script:ScriptPath } | Should -Throw
    }

    It "应该只接受 Enable 或 Disable" {
        { & $script:ScriptPath -Action "Invalid" } | Should -Throw
    }
}

Describe "usb-redirection.ps1 功能测试" {
    It "禁用 USB 重定向应输出标准 JSON 且 success=true" -Skip:(-not $script:IsAdmin) {
        $result = & $script:ScriptPath -Action Disable 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
        $json   = $result | ConvertFrom-Json
        $json.success          | Should -Be $true
        $json.data.need_reboot | Should -Be $true
        $json.data.action      | Should -Be 'Disable'
    }

    It "启用 USB 重定向应输出标准 JSON 且 success=true" -Skip:(-not $script:IsAdmin) {
        $result = & $script:ScriptPath -Action Enable 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
        $json   = $result | ConvertFrom-Json
        $json.success          | Should -Be $true
        $json.data.need_reboot | Should -Be $true
        $json.data.action      | Should -Be 'Enable'
    }
}
