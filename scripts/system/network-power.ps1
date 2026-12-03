#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\common\json-output.ps1')

try {
    $adapters = @(Get-NetAdapterPowerManagement -Name '*' | ForEach-Object {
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
    Write-JsonError -Message $_.Exception.Message -ErrorCode 'NETWORK_POWER_QUERY_FAILED'
    exit 1
}
