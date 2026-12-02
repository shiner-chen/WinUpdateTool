#Requires -Version 5.1
<#
.SYNOPSIS
    电源计划切换
.DESCRIPTION
    切换到指定的电源计划（高性能/平衡/节能）
.PARAMETER Mode
    high_performance, balanced, 或 power_saver
.EXAMPLE
    .\power-plan.ps1 -Mode high_performance
#>

param(
    [Parameter(Mandatory=$true)]
    [ValidateSet('high_performance', 'balanced', 'power_saver')]
    [string]$Mode
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# 导入通用模块
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
. (Join-Path $scriptDir '..\common\logger.ps1')
. (Join-Path $scriptDir '..\common\admin-check.ps1')
. (Join-Path $scriptDir '..\common\json-output.ps1')

$logFile = Get-MaintenanceLogPath 'power-plan.log'

# 电源计划 GUID 映射
$PowerPlans = @{
    'high_performance' = @{
        guid = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
        name = '高性能'
    }
    'balanced' = @{
        guid = '381b4222-f694-41f0-9685-ff5bb260df2e'
        name = '平衡'
    }
    'power_saver' = @{
        guid = 'a1841308-3541-4fab-bc81-f71556f20b4a'
        name = '节能'
    }
}

function Invoke-PowerCfg {
    param([string[]]$Arguments)

    $output = & powercfg @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "powercfg 执行失败 (exit code $LASTEXITCODE): $output"
    }
    return $output
}

try {
    Assert-Admin | Out-Null

    $plan = $PowerPlans[$Mode]

    Write-Log -LogFile $logFile -Level INFO -Message "切换到$($plan.name)电源计划"

    # 获取当前电源计划
    $currentScheme = Invoke-PowerCfg -Arguments @('/getactivescheme')
    Write-Log -LogFile $logFile -Level INFO -Message "当前电源计划：$($currentScheme -join ' ')"

    # 切换到指定计划
    try {
        Invoke-PowerCfg -Arguments @('/setactive', $plan.guid) | Out-Null
        Write-Log -LogFile $logFile -Level OK -Message "已切换到$($plan.name)模式"
    }
    catch {
        Write-Log -LogFile $logFile -Level ERROR -Message "切换失败：$($_.Exception.Message)"
        throw
    }

    # 验证切换结果
    $newScheme = Invoke-PowerCfg -Arguments @('/getactivescheme')
    $success = $newScheme -match $plan.guid

    if ($success) {
        Write-Log -LogFile $logFile -Level OK -Message "电源计划切换成功"

        Write-JsonOutput -Success $true -Message "已切换到$($plan.name)模式" -Data @{
            previous_scheme = $currentScheme -join ' '
            current_scheme = $newScheme -join ' '
            mode = $Mode
            plan_name = $plan.name
        }
    }
    else {
        throw "电源计划切换验证失败"
    }
}
catch {
    Write-Log -LogFile $logFile -Level ERROR -Message "操作失败：$($_.Exception.Message)"
    $code = if ($_.Exception -is [UnauthorizedAccessException]) { 'PERMISSION_DENIED' } else { 'POWER_PLAN_ERROR' }
    Write-JsonError -Message $_.Exception.Message -ErrorCode $code
    exit 1
}
