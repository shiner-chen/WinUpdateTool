#Requires -Version 5.1
<#
.SYNOPSIS
    回滚电源设置
.DESCRIPTION
    恢复 USB 节能、USB 重定向、睡眠休眠到默认状态
.EXAMPLE
    .\rollback.ps1
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# 导入通用模块
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
. (Join-Path $scriptDir '..\common\logger.ps1')
. (Join-Path $scriptDir '..\common\admin-check.ps1')
. (Join-Path $scriptDir '..\common\json-output.ps1')

$logFile = Get-MaintenanceLogPath 'rollback.log'

try {
    Assert-Admin | Out-Null
    Write-Log -LogFile $logFile -Level INFO -Message '开始回滚电源设置'

    $results = @{}
    $steps = @(
        @{ key = 'power_plan'; label = '切换到平衡电源模式'; script = 'power-plan.ps1'; arguments = @{ Mode = 'balanced' } }
        @{ key = 'usb_suspend'; label = '启用 USB 选择性挂起'; script = 'usb-selective-suspend.ps1'; arguments = @{ Action = 'Enable' } }
        @{ key = 'usb_redirect'; label = '恢复 USB 重定向策略'; script = 'usb-redirection.ps1'; arguments = @{ Action = 'Enable' } }
        @{ key = 'sleep'; label = '启用自动睡眠和休眠'; script = 'sleep-hibernate.ps1'; arguments = @{ Action = 'Enable' } }
    )

    foreach ($step in $steps) {
        Write-Log -LogFile $logFile -Level INFO -Message $step.label
        try {
            if ($step.key -eq 'sleep' -and $results.power_plan -ne 'success') {
                throw '未切换到平衡电源模式，无法恢复该方案的睡眠设置'
            }
            $scriptPath = Join-Path $scriptDir $step.script
            $arguments = $step.arguments
            $json = & $scriptPath @arguments | Where-Object { $_ -is [string] -and $_.StartsWith('{') } | Select-Object -Last 1
            if (-not $json) { throw '子脚本未返回结果' }
            $result = $json | ConvertFrom-Json
            if (-not $result.success) { throw $result.message }

            $results[$step.key] = 'success'
            Write-Log -LogFile $logFile -Level OK -Message $result.message
        }
        catch {
            $results[$step.key] = "failed: $($_.Exception.Message)"
            Write-Log -LogFile $logFile -Level WARN -Message "$($step.label)失败：$($_.Exception.Message)"
        }
    }

    $successCount = @($results.Values | Where-Object { $_ -eq 'success' }).Count
    $totalCount = $results.Count
    if ($successCount -ne $totalCount) {
        Write-JsonError -Message "回滚完成，$successCount/$totalCount 项成功，请查看操作日志" -ErrorCode 'ROLLBACK_INCOMPLETE' -Data $results
        exit 1
    }
    Write-JsonOutput -Success $true -Message "已恢复预设电源设置（$successCount/$totalCount 项成功）" -Data $results
}
catch {
    Write-Log -LogFile $logFile -Level ERROR -Message "回滚失败：$($_.Exception.Message)"
    $code = if ($_.Exception -is [UnauthorizedAccessException]) { 'PERMISSION_DENIED' } else { 'ROLLBACK_ERROR' }
    Write-JsonError -Message $_.Exception.Message -ErrorCode $code
    exit 1
}
