#Requires -Version 5.1
param([switch]$Disable)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\common\json-output.ps1')

. (Join-Path $PSScriptRoot '..\common\admin-check.ps1')

try {
    $adapters = @(Get-NetAdapterPowerManagement -Name '*')
    if ($Disable) {
        if (-not (Test-IsAdmin)) {
            throw [UnauthorizedAccessException]::new('请以管理员身份启动维护工具。')
        }
        $changed = 0
        $supported = 0
        $failures = @()
        foreach ($adapter in $adapters) {
            $settings = @{}
            foreach ($property in 'SelectiveSuspend', 'DeviceSleepOnDisconnect') {
                if ([string]$adapter.$property -in 'Enabled', 'Disabled') {
                    $supported++
                    if ([string]$adapter.$property -eq 'Enabled') { $settings[$property] = 'Disabled' }
                }
            }
            if (-not $settings.Count) { continue }
            try {
                Set-NetAdapterPowerManagement -InputObject $adapter -NoRestart @settings
                $changed++
            } catch {
                $failures += @{ adapter = $adapter.Name; message = $_.Exception.Message }
            }
        }
        $result = @{ changed_adapters = $changed; failures = $failures; reboot_required = $changed -gt 0 }
        if (-not $supported -or $failures.Count) {
            $message = if ($failures.Count) { "$($failures.Count) 个网卡的设置未完成。" } else { '网卡驱动未提供可配置的节能功能。' }
            Write-JsonError -ErrorCode 'NETWORK_POWER_CHANGE_INCOMPLETE' -Message $message -Data $result
            exit 1
        }
        Write-JsonOutput -Success $true -Message "已为 $changed 个网卡关闭受支持的选择性挂起或断开后睡眠功能。" -Data $result
        return
    }
    $adapters = @($adapters | ForEach-Object {
        @{
            name = [string]$_.Name
            description = [string]$_.InterfaceDescription
            allow_computer_to_turn_off_device = [string]$_.AllowComputerToTurnOffDevice
            selective_suspend = [string]$_.SelectiveSuspend
            device_sleep_on_disconnect = [string]$_.DeviceSleepOnDisconnect
        }
    })
    Write-JsonOutput -Success $true -Message "已读取 $($adapters.Count) 个网卡的电源管理状态。" -Data @{ adapters = $adapters }
} catch {
    $code = if ($_.Exception -is [UnauthorizedAccessException]) { 'PERMISSION_DENIED' } else { 'NETWORK_POWER_FAILED' }
    Write-JsonError -Message $_.Exception.Message -ErrorCode $code
    exit 1
}
