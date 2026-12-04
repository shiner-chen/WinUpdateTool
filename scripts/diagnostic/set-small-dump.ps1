#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\common\admin-check.ps1')
. (Join-Path $PSScriptRoot '..\common\json-output.ps1')

try {
    if (-not (Test-IsAdmin)) {
        throw [UnauthorizedAccessException]::new('请以管理员身份启动维护工具。')
    }
    $path = 'HKLM:\SYSTEM\CurrentControlSet\Control\CrashControl'
    $previous = Get-ItemPropertyValue -LiteralPath $path -Name CrashDumpEnabled
    if ($previous -ne 3) {
        Set-ItemProperty -LiteralPath $path -Name CrashDumpEnabled -Value 3 -Type DWord
    }
    $actual = Get-ItemPropertyValue -LiteralPath $path -Name CrashDumpEnabled
    if ($actual -ne 3) { throw '未能读回小内存转储设置。' }
    Write-JsonOutput -Success $true -Message '当前已配置为小内存转储。' -Data @{
        current_type = 'small'; previous_setting = $previous; reboot_required = $previous -ne 3
    }
} catch {
    $code = if ($_.Exception -is [UnauthorizedAccessException]) { 'PERMISSION_DENIED' } else { 'DUMP_CONFIGURATION_FAILED' }
    Write-JsonError -ErrorCode $code -Message $_.Exception.Message
    exit 1
}
