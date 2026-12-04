#Requires -Version 5.1
<#
.SYNOPSIS
    日志记录模块
.DESCRIPTION
    提供统一的日志记录功能，支持多个日志级别和文件输出
.NOTES
    这是一个独立的可重用模块
#>

function Get-MaintenanceLogPath {
    param([Parameter(Mandatory=$true)][string]$Name)

    $root = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { [IO.Path]::GetTempPath() }
    $logs = if ($env:ADLINK_MAINTENANCE_LOG_DIR) { $env:ADLINK_MAINTENANCE_LOG_DIR } else { Join-Path $root 'ADLINK Maintenance Tool\Logs' }
    return (Join-Path $logs $Name)
}

function Write-Log {
    <#
    .SYNOPSIS
        写入日志消息
    .PARAMETER LogFile
        日志文件路径
    .PARAMETER Level
        日志级别：INFO, OK, WARN, ERROR
    .PARAMETER Message
        日志消息内容
    .EXAMPLE
        Write-Log -LogFile "C:\logs\app.log" -Level INFO -Message "Application started"
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [string]$LogFile,

        [Parameter(Mandatory=$false)]
        [ValidateSet('INFO','OK','WARN','ERROR')]
        [string]$Level = 'INFO',

        [Parameter(Mandatory=$true)]
        [string]$Message
    )

    $timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $logLine = "[$timestamp] [$Level]  $Message"

    # 确保日志目录存在
    $logDir = Split-Path -Parent $LogFile
    if ($logDir -and -not (Test-Path $logDir)) {
        New-Item -Path $logDir -ItemType Directory -Force | Out-Null
    }

    # 写入文件
    Add-Content -LiteralPath $LogFile -Value $logLine -Encoding UTF8

    # 控制台输出（带颜色）
    switch ($Level) {
        'OK'    { Write-Host $logLine -ForegroundColor Green  }
        'WARN'  { Write-Host $logLine -ForegroundColor Yellow }
        'ERROR' { Write-Host $logLine -ForegroundColor Red    }
        default { Write-Host $logLine }
    }
}

function Write-Section {
    <#
    .SYNOPSIS
        写入分隔符和标题
    .PARAMETER LogFile
        日志文件路径
    .PARAMETER Title
        章节标题
    .EXAMPLE
        Write-Section -LogFile "C:\logs\app.log" -Title "Starting Installation"
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [string]$LogFile,

        [Parameter(Mandatory=$true)]
        [string]$Title
    )

    $separator = '=' * 60

    # 控制台输出
    Write-Host "`n$separator" -ForegroundColor Cyan
    Write-Host "  $Title" -ForegroundColor Cyan
    Write-Host "$separator`n" -ForegroundColor Cyan

    # 写入日志文件
    Write-Log -LogFile $LogFile -Level INFO -Message "===== $Title ====="
}

# 导出函数
# dot-source 加载时无需 Export-ModuleMember
