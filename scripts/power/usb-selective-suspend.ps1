#Requires -Version 5.1
<#
.SYNOPSIS
    USB 选择性挂起控制
.DESCRIPTION
    禁用或启用 USB 选择性挂起功能（全局注册表 + 设备电源管理）
.PARAMETER Action
    Enable 或 Disable
.EXAMPLE
    .\usb-selective-suspend.ps1 -Action Disable
#>

param(
    [Parameter(Mandatory=$true)]
    [ValidateSet('Enable', 'Disable')]
    [string]$Action
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# 导入通用模块
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
. (Join-Path $scriptDir '..\common\logger.ps1')
. (Join-Path $scriptDir '..\common\admin-check.ps1')
. (Join-Path $scriptDir '..\common\json-output.ps1')

$logFile = Get-MaintenanceLogPath 'usb-selective-suspend.log'

try {
    Assert-Admin | Out-Null

    Write-Log -LogFile $logFile -Level INFO -Message "开始${Action} USB 选择性挂起"

    $results = @{
        registry_success = $false
        devices_modified = 0
        devices_failed = 0
    }

    # 层A：全局注册表禁用 USB 选择性挂起
    try {
        $usbSvc = 'HKLM:\SYSTEM\CurrentControlSet\Services\USB'
        if (-not (Test-Path $usbSvc)) {
            New-Item -Path $usbSvc -Force | Out-Null
        }

        $value = if ($Action -eq 'Disable') { 1 } else { 0 }
        Set-ItemProperty -Path $usbSvc -Name 'DisableSelectiveSuspend' -Value $value -Type DWord -Force

        $results.registry_success = $true
        Write-Log -LogFile $logFile -Level OK -Message "[层A] USB 选择性挂起全局注册表已设置为 $Action"
    }
    catch {
        Write-Log -LogFile $logFile -Level ERROR -Message "[层A] 注册表设置失败：$($_.Exception.Message)"
        throw
    }

    # 层B：设备管理器 → 通用串行总线控制器 → 所有设备 → 电源管理
    try {
        $enable = ($Action -eq 'Enable')
        $usbDevices = Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceEnable -ErrorAction SilentlyContinue |
                      Where-Object { $_.InstanceName -like '*USB*' }

        if ($usbDevices) {
            foreach ($device in $usbDevices) {
                try {
                    $device.Enable = $enable
                    $device | Set-CimInstance -ErrorAction Stop
                    $results.devices_modified++
                }
                catch {
                    $results.devices_failed++
                    Write-Log -LogFile $logFile -Level WARN -Message "[层B] 设备设置失败：$($_.Exception.Message)"
                }
            }

            Write-Log -LogFile $logFile -Level OK -Message "[层B] 成功设置 $($results.devices_modified) 个 USB 设备，失败 $($results.devices_failed) 个"
        }
        else {
            Write-Log -LogFile $logFile -Level INFO -Message "[层B] 未找到带电源管理选项的 USB 设备"
        }
    }
    catch {
        Write-Log -LogFile $logFile -Level WARN -Message "[层B] 设备设置过程出错：$($_.Exception.Message)"
    }

    Write-Log -LogFile $logFile -Level OK -Message "USB 选择性挂起${Action}完成"

    if ($results.devices_failed -gt 0) {
        Write-JsonError -Message "USB 全局设置已更新，$($results.devices_failed) 个设备设置失败" -ErrorCode 'USB_SUSPEND_INCOMPLETE' -Data $results
        exit 1
    }
    $actionName = if ($Action -eq 'Enable') { '启用' } else { '禁用' }
    Write-JsonOutput -Success $true -Message "USB 选择性挂起已$actionName" -Data $results
}
catch {
    Write-Log -LogFile $logFile -Level ERROR -Message "操作失败：$($_.Exception.Message)"
    $code = if ($_.Exception -is [UnauthorizedAccessException]) { 'PERMISSION_DENIED' } else { 'USB_SUSPEND_ERROR' }
    Write-JsonError -Message $_.Exception.Message -ErrorCode $code
    exit 1
}
