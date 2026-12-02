#Requires -Version 5.1
<#
.SYNOPSIS
    USB 重定向（RemoteFX）控制
.DESCRIPTION
    禁用或启用 RemoteFX USB 设备重定向（通过组策略 Registry.pol）
.PARAMETER Action
    Enable 或 Disable
.NOTES
    需要重启才能完全生效
.EXAMPLE
    .\usb-redirection.ps1 -Action Disable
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
. (Join-Path $scriptDir '..\registry-pol\pol-reader.ps1')
. (Join-Path $scriptDir '..\registry-pol\pol-remover.ps1')
. (Join-Path $scriptDir '..\registry-pol\pol-writer.ps1')
. (Join-Path $scriptDir '..\registry-pol\gpt-updater.ps1')

$logFile = Get-MaintenanceLogPath 'usb-redirection.log'

# RemoteFX USB 重定向的策略键和值名
$polKey   = 'SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services\Client'
$valName  = 'fUsbRedirectionEnableMode'
# RemoteFX USB 重定向 CSE GUID
$csGuid   = '{4BCD6CDE-777B-48B6-9804-43568E23545D}'

try {
    Assert-Admin | Out-Null

    Write-Log -LogFile $logFile -Level INFO -Message "开始${Action} USB 重定向（RemoteFX）"

    if ($Action -eq 'Disable') {
        # 写入 **del.valueName 记录 → gpedit 显示"已禁用"
        $delValName = "**del.$valName"
        $dataBytes  = [System.Text.Encoding]::Unicode.GetBytes([char]0)  # REG_SZ 空字符串
        Write-RegPolRecord -Key $polKey -ValueName $delValName -Type 1 -Data $dataBytes

        Write-Log -LogFile $logFile -Level OK -Message "组策略记录已写入（禁用 USB 重定向）"

        # 更新 gpt.ini（登记 CSE，递增版本号）
        Update-GptIni -CseGuids @($csGuid)
        Write-Log -LogFile $logFile -Level OK -Message "gpt.ini 已更新"
    }
    else {
        # 启用：从 pol 文件中删除记录（恢复"未配置"）
        $polFile  = "$env:SystemRoot\System32\GroupPolicy\Machine\Registry.pol"
        $bytes    = Get-RegPolContent -PolFile $polFile
        $delVal   = "**del.$valName"
        $bytes    = Remove-RegPolRecord -Bytes $bytes -Key $polKey -ValueName $delVal
        $bytes    = Remove-RegPolRecord -Bytes $bytes -Key $polKey -ValueName $valName
        if ($bytes.Length -gt 8) {
            [System.IO.File]::WriteAllBytes($polFile, $bytes)
        }
        else {
            # pol 文件只剩头部，直接删除
            Remove-RegPolFile -PolFile $polFile
        }

        Write-Log -LogFile $logFile -Level OK -Message "组策略记录已清除（启用 USB 重定向）"

        Update-GptIni -CseGuids @($csGuid)
        Write-Log -LogFile $logFile -Level OK -Message "gpt.ini 已更新"
    }

    # 刷新组策略
    try {
        $gpResult = & gpupdate /target:computer /force /wait:30 2>&1
        if ($LASTEXITCODE -ne 0) { throw "gpupdate 退出代码 $LASTEXITCODE" }
        Write-Log -LogFile $logFile -Level INFO -Message "组策略已刷新：$($gpResult -join ' ')"
    }
    catch {
        Write-Log -LogFile $logFile -Level WARN -Message "gpupdate 执行失败：$($_.Exception.Message)"
    }

    Write-Log -LogFile $logFile -Level OK -Message "USB 重定向已${Action}（需重启生效）"

    $message = if ($Action -eq 'Disable') { '已禁用本地 USB 重定向策略，重启后生效' } else { '本地 USB 重定向策略已恢复为未配置，重启后生效' }
    Write-JsonOutput -Success $true -Message $message -Data @{
        action      = $Action
        need_reboot = $true
    }
}
catch {
    Write-Log -LogFile $logFile -Level ERROR -Message "操作失败：$($_.Exception.Message)"
    $code = if ($_.Exception -is [UnauthorizedAccessException]) { 'PERMISSION_DENIED' } else { 'USB_REDIRECT_ERROR' }
    Write-JsonError -Message $_.Exception.Message -ErrorCode $code
    exit 1
}
