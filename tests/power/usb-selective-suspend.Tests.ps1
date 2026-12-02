#Requires -Modules Pester

BeforeAll {
    $here = Split-Path -Parent $PSCommandPath
    $root = Split-Path -Parent (Split-Path -Parent $here)
    $script:ScriptPath = "$root\scripts\power\usb-selective-suspend.ps1"
    $script:IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

Describe "USB Selective Suspend" {
    Context "参数验证" {
        It "应该要求 Action 参数" {
            { & $script:ScriptPath } | Should -Throw
        }

        It "应该只接受 Enable 或 Disable" {
            { & $script:ScriptPath -Action "Invalid" } | Should -Throw
        }
    }

    Context "权限检查" {
        It "应该要求管理员权限" -Skip:$true {
            # 需要在非管理员权限下手动验证
        }
    }

    Context "功能测试" {
        It "应该成功禁用 USB 选择性挂起" -Skip:(-not $script:IsAdmin) {
            $result = & $script:ScriptPath -Action Disable 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
            $json = $result | ConvertFrom-Json
            $json.success | Should -Be $true
            $json.data.registry_success | Should -Be $true
        }

        It "应该输出标准 JSON 格式" -Skip:(-not $script:IsAdmin) {
            $result = & $script:ScriptPath -Action Enable 2>&1 | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
            $json = $result | ConvertFrom-Json
            $json.success          | Should -Not -BeNullOrEmpty
            $json.message          | Should -Not -BeNullOrEmpty
            $json.data             | Should -Not -BeNullOrEmpty
        }
    }
}
