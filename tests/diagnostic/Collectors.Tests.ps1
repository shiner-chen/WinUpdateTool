BeforeAll {
    $scripts = Join-Path $PSScriptRoot '..\..\scripts\diagnostic'
    . (Join-Path $scripts 'collector-common.ps1')
}
Describe '诊断采集' {
    It '标记日志范围不完整' {
        (Get-DiagnosticCoverage -Source 'System' -Start 10 -End 90 -Oldest 20 -Count 0 -Limited $false).status | Should -Be partial_history
    }
    It '区分完整覆盖内没有匹配记录' {
        (Get-DiagnosticCoverage -Source 'System' -Start 10 -End 90 -Oldest 1 -Count 0 -Limited $false).status | Should -Be empty
    }
    It '读取成功的 SetupAPI 安装段' {
        [string[]]$lines = @(
            '>>>  [Device Install - PCI\VEN_1234&DEV_5678]'
            '>>>  Section start 2026/12/01 10:00:00.000'
            '     inf: Published Inf Path: C:\Windows\INF\oem42.inf'
            '<<<  [Exit status: SUCCESS]'
        )
        $result = @(ConvertFrom-SetupApiLog -Lines $lines)
        $result.Count | Should -Be 1
        $result[0].inf | Should -Be 'oem42.inf'
        $result[0].component_id | Should -Be 'PCI\VEN_1234&DEV_5678'
    }
}
