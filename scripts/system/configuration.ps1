#Requires -Version 5.1
param(
    [Parameter(Mandatory=$true)][ValidateSet('firewall','automatic-updates','defender')][string]$Setting,
    [switch]$Enable
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\common\admin-check.ps1')
. (Join-Path $PSScriptRoot '..\common\json-output.ps1')

try {
    if ($Enable -and -not (Test-IsAdmin)) {
        throw [UnauthorizedAccessException]::new('请以管理员身份启动维护工具，再修改系统配置。')
    }
    switch ($Setting) {
        'firewall' {
            $names = @('Domain','Private','Public')
            if ($Enable) {
                Set-NetFirewallProfile -Name $names -Enabled True -PolicyStore PersistentStore
            }
            $profiles = @(Get-NetFirewallProfile -Name $names -PolicyStore ActiveStore | ForEach-Object {
                @{
                    name = [string]$_.Name
                    enabled = switch ([string]$_.Enabled) { True { $true }; False { $false }; default { $null } }
                }
            })
            if ($profiles.Count -ne $names.Count) { throw '未能读取全部 Windows 防火墙配置文件。' }
            $enabledCount = @($profiles | Where-Object { $_.enabled -eq $true }).Count
            $data = @{ profiles = $profiles }
            if ($Enable -and $enabledCount -ne $names.Count) {
                Write-JsonError -ErrorCode 'SETTING_NOT_EFFECTIVE' -Message '仍有防火墙配置未确认启用。请查看实际状态及组织策略。' -Data $data
                exit 1
            }
            $message = "Windows 防火墙已启用 $enabledCount/$($profiles.Count) 个配置文件。"
        }
        'automatic-updates' {
            $policyPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
            if ($Enable) {
                if (-not (Test-Path -LiteralPath $policyPath)) {
                    New-Item -Path $policyPath -Force | Out-Null
                }
                New-ItemProperty -LiteralPath $policyPath -Name NoAutoUpdate -PropertyType DWord -Value 0 -Force | Out-Null
            }
            $policy = $null
            if (Test-Path -LiteralPath $policyPath) {
                $property = (Get-ItemProperty -LiteralPath $policyPath).PSObject.Properties['NoAutoUpdate']
                if ($property) { $policy = $property.Value }
            }
            $policyState = if ($null -eq $policy) { 'not_configured' }
                elseif ($policy -eq 0) { 'enabled' }
                elseif ($policy -eq 1) { 'disabled' }
                else { 'unknown' }
            $data = @{ policy = $policyState }
            if ($Enable -and $policyState -ne 'enabled') {
                Write-JsonError -ErrorCode 'SETTING_NOT_EFFECTIVE' -Message '未能确认自动更新策略已启用。' -Data $data
                exit 1
            }
            $message = switch ($policyState) {
                'enabled' { '注册表策略允许 Windows 自动更新。调度由 Windows 和组织策略管理。' }
                'disabled' { '注册表策略禁止 Windows 自动更新。' }
                'not_configured' { '未配置禁止或允许自动更新的注册表策略。' }
                default { 'Windows 自动更新策略值未知。' }
            }
        }
        'defender' {
            if (-not (Get-Command Get-MpComputerStatus -ErrorAction SilentlyContinue)) {
                Write-JsonError -ErrorCode 'SETTING_UNAVAILABLE' -Message '此 Windows 环境没有提供 Defender 状态接口。'
                exit 1
            }
            if ($Enable) { Set-MpPreference -DisableRealtimeMonitoring $false }
            $status = Get-MpComputerStatus
            if ($null -eq $status -or $null -eq $status.RealTimeProtectionEnabled) {
                throw '未能读取 Defender 实时保护状态。'
            }
            $data = @{
                realtime_enabled = [bool]$status.RealTimeProtectionEnabled
                tamper_protected = $( if ($status.PSObject.Properties['IsTamperProtected']) { $status.IsTamperProtected } )
                running_mode = $( if ($status.PSObject.Properties['AMRunningMode']) { $status.AMRunningMode } )
            }
            if ($Enable -and -not $data.realtime_enabled) {
                Write-JsonError -ErrorCode 'SETTING_NOT_EFFECTIVE' -Message 'Defender 实时保护仍未启用。请查看运行模式及组织策略。' -Data $data
                exit 1
            }
            $message = if ($data.realtime_enabled) { 'Defender 实时保护已启用。' } else { 'Defender 实时保护已关闭。' }
        }
    }
    Write-JsonOutput -Success $true -Message $message -Data $data
} catch {
    $code = if ($_.Exception -is [UnauthorizedAccessException] -or $_.CategoryInfo.Category -eq 'PermissionDenied') { 'PERMISSION_DENIED' } else { 'SETTING_FAILED' }
    Write-JsonError -Message $_.Exception.Message -ErrorCode $code
    exit 1
}
