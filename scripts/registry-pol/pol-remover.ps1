#Requires -Version 5.1
<#
.SYNOPSIS
    Registry.pol 记录删除模块
.DESCRIPTION
    从 pol 文件字节数组中删除指定 Key+ValueName 的记录
.NOTES
    独立可重用模块
#>

function Remove-RegPolRecord {
    <#
    .SYNOPSIS
        从 pol 字节数组中删除指定记录
    .PARAMETER Bytes
        pol 文件完整字节数组
    .PARAMETER Key
        注册表键路径
    .PARAMETER ValueName
        值名称
    .EXAMPLE
        $bytes = Remove-RegPolRecord -Bytes $bytes -Key 'SOFTWARE\Policies\Test' -ValueName 'Setting'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)] [byte[]]$Bytes,
        [Parameter(Mandatory=$true)] [string]$Key,
        [Parameter(Mandatory=$true)] [string]$ValueName
    )

    $records = Read-RegPolRecords -Bytes $Bytes
    $stream = [IO.MemoryStream]::new()
    try {
        $stream.Write($Bytes, 0, 8)
        foreach ($record in $records) {
            if ($record.Key -ne $Key -or $record.ValueName -ne $ValueName) {
                $stream.Write($Bytes, $record.Offset, $record.Length)
            }
        }
        return $stream.ToArray()
    }
    finally {
        $stream.Dispose()
    }
}

function Remove-RegPolFile {
    <#
    .SYNOPSIS
        删除整个 Registry.pol 文件
    .DESCRIPTION
        用于"恢复未配置"场景——删除 pol 文件即清除所有机器策略
    .PARAMETER PolFile
        pol 文件路径，默认系统路径
    .EXAMPLE
        Remove-RegPolFile
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$false)]
        [string]$PolFile = "$env:SystemRoot\System32\GroupPolicy\Machine\Registry.pol"
    )

    if (Test-Path $PolFile) {
        Remove-Item $PolFile -Force
    }
}

# dot-source 加载时无需 Export-ModuleMember
