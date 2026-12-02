#Requires -Version 5.1
<#
.SYNOPSIS
    Query power status
.DESCRIPTION
    Query current power plan, USB power save status, sleep and hibernate status
.EXAMPLE
    .\query-status.ps1
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Import common modules
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
. (Join-Path $scriptDir '..\common\logger.ps1')
. (Join-Path $scriptDir '..\common\json-output.ps1')

$logFile = Get-MaintenanceLogPath 'query-status.log'

function Get-PowerPlanName {
    param([string]$SchemeOutput)

    if ($SchemeOutput -match '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c|High performance') {
        return 'high_performance'
    }
    elseif ($SchemeOutput -match '381b4222-f694-41f0-9685-ff5bb260df2e|Balanced') {
        return 'balanced'
    }
    elseif ($SchemeOutput -match 'a1841308-3541-4fab-bc81-f71556f20b4a|Power saver') {
        return 'power_saver'
    }
    else {
        return 'unknown'
    }
}

try {
    Write-Log -LogFile $logFile -Level INFO -Message 'Query power status'

    $status = @{}

    # 1. Query current power plan
    try {
        $scheme = & powercfg /getactivescheme 2>&1
        if ($LASTEXITCODE -ne 0) { throw "powercfg /getactivescheme exited $LASTEXITCODE" }
        $status.power_plan = Get-PowerPlanName -SchemeOutput ($scheme -join ' ')
        $status.power_plan_raw = $scheme -join ' '
    }
    catch {
        $status.power_plan = 'unknown'
        $status.power_plan_error = $_.Exception.Message
    }

    # 2. Query USB selective suspend (global)
    try {
        $usbSvc = 'HKLM:\SYSTEM\CurrentControlSet\Services\USB'
        if (Test-Path $usbSvc) {
            $entry = Get-ItemProperty -Path $usbSvc -ErrorAction Stop
            $setting = $entry.PSObject.Properties['DisableSelectiveSuspend']
            $value = if ($setting) { $setting.Value } else { 0 }
            $status.usb_selective_suspend = if ($value -eq 1) { 'disabled' } else { 'enabled' }
        }
        else {
            $status.usb_selective_suspend = 'enabled'
        }
    }
    catch {
        $status.usb_selective_suspend = 'unknown'
    }

    # 3. Query USB device power management
    try {
        $usbDevices = @(Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceEnable -ErrorAction SilentlyContinue |
                      Where-Object { $_.InstanceName -like '*USB*' })

        if ($usbDevices) {
            $disabledCount = @($usbDevices | Where-Object { -not $_.Enable }).Count
            $totalCount = $usbDevices.Count
            $status.usb_device_power_management = @{
                total_devices = $totalCount
                disabled_count = $disabledCount
                all_disabled = ($disabledCount -eq $totalCount)
            }
        }
        else {
            $status.usb_device_power_management = @{
                total_devices = 0
                message = 'No USB devices with power management found'
            }
        }
    }
    catch {
        $status.usb_device_power_management_error = $_.Exception.Message
    }

    # 4. Query sleep settings - always populate 'sleep' field, fall back to -1 on error
    $status.sleep = @{
        standby           = -1
        hibernate         = -1
        standby_disabled  = $false
        hibernate_disabled = $false
    }
    try {
        $sleepTimeout     = & powercfg /q SCHEME_CURRENT SUB_SLEEP STANDBYIDLE 2>&1
        $hibernateTimeout = & powercfg /q SCHEME_CURRENT SUB_SLEEP HIBERNATEIDLE 2>&1

        # powercfg lists possible ranges first, then the current AC and DC indexes.
        # Use the final two hexadecimal lines so this works across Windows locales.
        $standbyIndexes = @($sleepTimeout -match '0x[0-9a-f]{8}\s*$')
        $hibernateIndexes = @($hibernateTimeout -match '0x[0-9a-f]{8}\s*$')
        if ($standbyIndexes.Count -ge 2 -and $standbyIndexes[-2] -match '0x([0-9a-f]{8})\s*$') {
            $status.sleep.standby = [Convert]::ToUInt32($matches[1], 16)
        }
        if ($hibernateIndexes.Count -ge 2 -and $hibernateIndexes[-2] -match '0x([0-9a-f]{8})\s*$') {
            $status.sleep.hibernate = [Convert]::ToUInt32($matches[1], 16)
        }
        $status.sleep.standby_disabled   = ($status.sleep.standby -eq 0)
        $status.sleep.hibernate_disabled = ($status.sleep.hibernate -eq 0)
    }
    catch {
        $status.sleep.error = $_.Exception.Message
    }

    try {
        . (Join-Path $scriptDir '..\registry-pol\pol-reader.ps1')
        $records = Read-RegPolRecords -Bytes (Get-RegPolContent)
        $clientPolicy = 'SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services\Client'
        if ($records | Where-Object { $_.Key -eq $clientPolicy -and $_.ValueName -eq '**del.fUsbRedirectionEnableMode' }) {
            $status.usb_redirection_policy = 'disabled'
        }
        elseif ($records | Where-Object { $_.Key -eq $clientPolicy -and $_.ValueName -eq 'fUsbRedirectionEnableMode' }) {
            $status.usb_redirection_policy = 'configured'
        }
        else {
            $status.usb_redirection_policy = 'not_configured'
        }
    }
    catch {
        $status.usb_redirection_policy = 'unknown'
    }

    Write-Log -LogFile $logFile -Level OK -Message 'Power status query completed'

    Write-JsonOutput -Success $true -Message 'Power status query successful' -Data $status
}
catch {
    Write-Log -LogFile $logFile -Level ERROR -Message "Query failed: $($_.Exception.Message)"
    Write-JsonError -Message $_.Exception.Message -ErrorCode 'QUERY_STATUS_ERROR'
    exit 1
}
