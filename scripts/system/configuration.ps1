#Requires -Version 5.1
param(
    [Parameter(Mandatory=$true)][ValidateSet('firewall','automatic-updates','defender')][string]$Setting,
    [switch]$Enable,
    [switch]$Disable
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\common\admin-check.ps1')
. (Join-Path $PSScriptRoot '..\common\json-output.ps1')

try {
    if ($Enable -and $Disable) {
        throw '系统设置操作无效。'
    }
    $changing = $Enable -or $Disable
    if ($changing -and -not (Test-IsAdmin)) {
        throw [UnauthorizedAccessException]::new('请以管理员身份启动维护工具，再修改系统配置。')
    }
    switch ($Setting) {
        'firewall' {
            $names = @('Domain','Private','Public')
            if ($Enable) {
                try {
                    if ((Get-Service -Name MpsSvc).Status -ne 'Running') {
                        Start-Service -Name MpsSvc
                    }
                } catch {
                    Write-JsonError -ErrorCode 'FIREWALL_SERVICE_FAILED' -Message ('无法启动 Windows 防火墙服务。' + $_.Exception.Message)
                    exit 1
                }
            }
            if ($changing) {
                $requested = if ($Enable) { 'True' } else { 'False' }
                Set-NetFirewallProfile -Name $names -Enabled $requested -PolicyStore PersistentStore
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
            if ($Enable) {
                try {
                    $service = Get-Service -Name MpsSvc
                    $data.service_running = ($service.Status -eq 'Running')
                } catch {
                    Write-JsonError -ErrorCode 'FIREWALL_SERVICE_FAILED' -Message ('无法确认 Windows 防火墙服务已运行。' + $_.Exception.Message) -Data $data
                    exit 1
                }
                if (-not $data.service_running) {
                    Write-JsonError -ErrorCode 'FIREWALL_SERVICE_FAILED' -Message 'Windows 防火墙服务尚未运行，请在 Windows 安全中心检查防火墙状态。' -Data $data
                    exit 1
                }
            }
            if ($changing) {
                $matchingCount = @($profiles | Where-Object { $_.enabled -eq [bool]$Enable }).Count
                if ($matchingCount -ne $names.Count) {
                    Write-JsonError -ErrorCode 'SETTING_NOT_EFFECTIVE' -Message '防火墙配置未完全达到所选状态。请查看实际状态及组织策略。' -Data $data
                    exit 1
                }
            }
            $message = "Windows 防火墙已启用 $enabledCount/$($profiles.Count) 个配置文件。"
        }
        'automatic-updates' {
            $policyPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
            if ($changing) {
                if (-not (Test-Path -LiteralPath $policyPath)) {
                    New-Item -Path $policyPath -Force | Out-Null
                }
                $value = if ($Enable) { 0 } else { 1 }
                New-ItemProperty -LiteralPath $policyPath -Name NoAutoUpdate -PropertyType DWord -Value $value -Force | Out-Null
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
            if ($Enable -and $policyState -eq 'enabled') {
                try {
                    $service = Get-Service -Name wuauserv
                    $data.service_available = ($service.StartType -ne 'Disabled')
                } catch {
                    Write-JsonError -ErrorCode 'UPDATE_SERVICE_UNAVAILABLE' -Message '已请求启用自动更新，但无法读取 Windows Update 服务状态。' -Data $data
                    exit 1
                }
                if (-not $data.service_available) {
                    Write-JsonError -ErrorCode 'UPDATE_SERVICE_UNAVAILABLE' -Message '自动更新策略允许更新，但 Windows Update 服务不可用。请在 Windows 更新设置中检查更新功能。' -Data $data
                    exit 1
                }
            }
            if ($changing) {
                $requested = if ($Enable) { 'enabled' } else { 'disabled' }
                if ($policyState -ne $requested) {
                    Write-JsonError -ErrorCode 'SETTING_NOT_EFFECTIVE' -Message '自动更新策略未达到所选状态。请查看实际状态及组织策略。' -Data $data
                    exit 1
                }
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
            $requestedAt = Get-Date
            $enableError = $null
            if ($Enable) {
                $status = Get-MpComputerStatus
                if ($null -eq $status -or $status.RealTimeProtectionEnabled -ne $true) {
                    try {
                        Set-MpPreference -DisableRealtimeMonitoring $false
                    } catch {
                        $enableError = $_.Exception.Message
                    }
                    for ($attempt = 0; $attempt -le 15; $attempt++) {
                        if ($attempt -gt 0) { Start-Sleep -Seconds 1 }
                        $status = Get-MpComputerStatus
                        if ($null -ne $status -and $status.RealTimeProtectionEnabled -eq $true) { break }
                    }
                }
            } else {
                if ($changing) { Set-MpPreference -DisableRealtimeMonitoring ([bool]$Disable) }
                $status = Get-MpComputerStatus
            }
            if ($null -eq $status -or $null -eq $status.RealTimeProtectionEnabled) {
                throw '未能读取 Defender 实时保护状态。'
            }
            $data = @{
                realtime_enabled = [bool]$status.RealTimeProtectionEnabled
                tamper_protected = $( if ($status.PSObject.Properties['IsTamperProtected']) { $status.IsTamperProtected } )
                running_mode = $( if ($status.PSObject.Properties['AMRunningMode']) { $status.AMRunningMode } )
            }
            if ($changing -and $data.realtime_enabled -ne [bool]$Enable) {
                $message = 'Defender 实时保护未达到所选状态。请查看 Windows 安全中心的运行状态及组织策略。'
                $code = 'SETTING_NOT_EFFECTIVE'
                if ($Enable) {
                    $message = '已请求启用 Defender 实时保护，但复查时仍处于关闭状态。'
                    $data.enable_error = $enableError
                    try {
                        $data.preference_disable_realtime_monitoring = (Get-MpPreference).DisableRealtimeMonitoring
                    } catch {
                        $data.preference_disable_realtime_monitoring = $null
                    }
                    try {
                        $filter = @{
                            LogName = 'Microsoft-Windows-Windows Defender/Operational'
                            Id = @(5000, 5001, 5013)
                            StartTime = $requestedAt
                        }
                        $data.recent_events = @(Get-WinEvent -FilterHashtable $filter | ForEach-Object {
                            $matchingBlock = $_.Id -eq 5013 -and
                                ($_.Properties.Value -match '\bDisableRealtimeMonitoring\b')
                            if ($_.Id -ne 5013 -or $matchingBlock) {
                                @{ id = $_.Id; time = $_.TimeCreated.ToString('o') }
                            }
                        })
                    } catch {
                        $data.recent_events = @()
                    }
                    if (@($data.recent_events | Where-Object { $_.id -eq 5013 }).Count -gt 0) {
                        $code = 'DEFENDER_TAMPER_BLOCKED'
                        $message = 'Windows 防篡改保护阻止了实时保护设置修改（事件 5013）。'
                    } elseif ($data.running_mode -like '*Passive*') {
                        $code = 'DEFENDER_PASSIVE_MODE'
                        $message = "Defender 处于 $($data.running_mode) 模式。请先确认当前由哪个防病毒提供程序保护设备。"
                    } elseif ($enableError) {
                        $message = 'Defender 实时保护启用失败。' + $enableError
                    }
                    $message += ' 请在 Windows 安全中心 → 病毒和威胁防护 → 管理设置中检查实时保护。'
                } elseif ($data.tamper_protected -eq $true) {
                    $message = 'Defender 实时保护仍处于开启状态，Windows 防篡改保护已开启。请查看 Windows 安全中心。'
                }
                Write-JsonError -ErrorCode $code -Message $message -Data $data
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
