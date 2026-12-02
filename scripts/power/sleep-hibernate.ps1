#Requires -Version 5.1
<#
.SYNOPSIS
    睡眠和休眠控制
.DESCRIPTION
    禁用或启用系统睡眠和休眠功能（通过电源选项设置）
.PARAMETER Action
    Enable 或 Disable
.EXAMPLE
    .\sleep-hibernate.ps1 -Action Disable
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

$logFile = Get-MaintenanceLogPath 'sleep-hibernate.log'

# 电源设置定义
$PowerSettings = @(
    @{ Desc = '自动睡眠'; Sub = 'SUB_SLEEP'; Set = 'STANDBYIDLE' }
    @{ Desc = '自动休眠'; Sub = 'SUB_SLEEP'; Set = 'HIBERNATEIDLE' }
)

function Invoke-PowerCfg {
    param([string[]]$Arguments)

    $output = & powercfg @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "powercfg 执行失败 (exit code $LASTEXITCODE): $output"
    }
    return $output
}

function Set-PowerSetting {
    param(
        [string]$SubGroup,
        [string]$Setting,
        [int]$Value
    )

    # 设置接通电源(AC)的值
    Invoke-PowerCfg -Arguments @('/setacvalueindex', 'SCHEME_CURRENT', $SubGroup, $Setting, $Value) | Out-Null
    # 设置使用电池(DC)的值
    Invoke-PowerCfg -Arguments @('/setdcvalueindex', 'SCHEME_CURRENT', $SubGroup, $Setting, $Value) | Out-Null
}

try {
    Assert-Admin | Out-Null

    Write-Log -LogFile $logFile -Level INFO -Message "开始${Action}睡眠和休眠"

    # 获取当前活动电源方案
    $scheme = Invoke-PowerCfg -Arguments @('/getactivescheme')
    Write-Log -LogFile $logFile -Level INFO -Message "当前电源方案：$($scheme -join ' ')"

    $results = @{
        settings_changed = 0
        settings_failed = 0
        details = @()
    }

    foreach ($item in $PowerSettings) {
        try {
            $value = if ($Action -eq 'Disable') { 0 } else { 1800 }  # 启用时设置为默认值

            Set-PowerSetting -SubGroup $item.Sub -Setting $item.Set -Value $value

            $results.settings_changed++
            $results.details += @{
                setting = $item.Desc
                value = $value
                status = 'success'
            }

            Write-Log -LogFile $logFile -Level OK -Message "$($item.Desc) 已设置为 $value"
        }
        catch {
            $results.settings_failed++
            $results.details += @{
                setting = $item.Desc
                error = $_.Exception.Message
                status = 'failed'
            }

            Write-Log -LogFile $logFile -Level WARN -Message "$($item.Desc) 设置失败：$($_.Exception.Message)"
        }
    }

    # 应用设置
    try {
        Invoke-PowerCfg -Arguments @('/setactive', 'SCHEME_CURRENT') | Out-Null
        Write-Log -LogFile $logFile -Level OK -Message "电源方案已激活"
    }
    catch {
        Write-Log -LogFile $logFile -Level WARN -Message "激活电源方案失败：$($_.Exception.Message)"
        Write-JsonError -Message "已写入部分电源配置，但激活电源方案失败：$($_.Exception.Message)" -ErrorCode 'SLEEP_HIBERNATE_INCOMPLETE' -Data $results
        exit 1
    }

    if ($results.settings_failed -gt 0) {
        Write-JsonError -Message "睡眠和休眠设置仅完成 $($results.settings_changed) 项，$($results.settings_failed) 项失败" -ErrorCode 'SLEEP_HIBERNATE_INCOMPLETE' -Data $results
        exit 1
    }
    $actionName = if ($Action -eq 'Enable') { '启用' } else { '禁用' }
    Write-Log -LogFile $logFile -Level OK -Message "自动睡眠和休眠已$actionName"
    Write-JsonOutput -Success $true -Message "自动睡眠和休眠已$actionName" -Data $results
}
catch {
    Write-Log -LogFile $logFile -Level ERROR -Message "操作失败：$($_.Exception.Message)"
    $code = if ($_.Exception -is [UnauthorizedAccessException]) { 'PERMISSION_DENIED' } else { 'SLEEP_HIBERNATE_ERROR' }
    Write-JsonError -Message $_.Exception.Message -ErrorCode $code
    exit 1
}
