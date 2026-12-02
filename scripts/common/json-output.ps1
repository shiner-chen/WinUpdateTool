#Requires -Version 5.1
<#
.SYNOPSIS
    标准 JSON 输出模块
.DESCRIPTION
    提供统一的 JSON 格式输出，供 Rust 后端解析
#>

# Windows PowerShell uses the console encoding for redirected standard output.
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

function Write-JsonOutput {
    <#
    .SYNOPSIS
        输出标准 JSON 格式结果
    .PARAMETER Success
        操作是否成功
    .PARAMETER Message
        消息内容
    .PARAMETER Data
        返回的数据（可选）
    .EXAMPLE
        Write-JsonOutput -Success $true -Message "操作成功" -Data @{count=5}
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [bool]$Success,

        [Parameter(Mandatory=$true)]
        [string]$Message,

        [Parameter(Mandatory=$false)]
        [hashtable]$Data = @{}
    )

    $result = @{
        success = $Success
        message = $Message
        data = $Data
        timestamp = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
    }

    # 输出紧凑的 JSON（Rust 易于解析）
    Write-Output ($result | ConvertTo-Json -Compress -Depth 10)
}

function Write-JsonError {
    <#
    .SYNOPSIS
        输出标准错误 JSON
    .PARAMETER Message
        错误消息
    .PARAMETER ErrorCode
        错误代码（可选）
    .EXAMPLE
        Write-JsonError -Message "文件不存在" -ErrorCode "FILE_NOT_FOUND"
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [string]$Message,

        [Parameter(Mandatory=$false)]
        [string]$ErrorCode = "UNKNOWN_ERROR",
        [hashtable]$Data
    )

    $result = @{
        success = $false
        message = $Message
        error_code = $ErrorCode
        timestamp = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
    }

    if ($PSBoundParameters.ContainsKey('Data')) { $result.data = $Data }

    Write-Output ($result | ConvertTo-Json -Compress -Depth 10)
}

# dot-source 加载時無需 Export-ModuleMember
