#Requires -Version 5.1
<#
.SYNOPSIS
    Registry.pol 写入模块
.DESCRIPTION
    向组策略 Registry.pol 文件写入一条记录（同名旧记录先删除）
.NOTES
    独立可重用模块
#>

# 导入 pol-reader 和 pol-remover（与本文件同目录）
# dot-source 时 $PSScriptRoot 有效；作为脚本直接运行时用 MyInvocation
$_polWriterDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
. (Join-Path $_polWriterDir 'pol-reader.ps1')
. (Join-Path $_polWriterDir 'pol-remover.ps1')

function Write-RegPolRecord {
    <#
    .SYNOPSIS
        写入一条 Registry.pol 记录
    .DESCRIPTION
        先删除同 Key+ValueName 的旧记录，再追加新记录
    .PARAMETER Key
        注册表键路径（不含 HKLM:\ 前缀）
    .PARAMETER ValueName
        值名称，支持 **del.xxx 形式
    .PARAMETER Type
        注册表类型（REG_SZ=1, REG_DWORD=4 等）
    .PARAMETER Data
        数据字节数组
    .PARAMETER PolFile
        pol 文件路径，默认系统路径
    .EXAMPLE
        Write-RegPolRecord -Key 'SOFTWARE\Policies\Test' -ValueName 'Setting' -Type 4 -Data ([BitConverter]::GetBytes([uint32]1))
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]  [string]$Key,
        [Parameter(Mandatory=$true)]  [string]$ValueName,
        [Parameter(Mandatory=$true)]  [uint32]$Type,
        [Parameter(Mandatory=$true)]  [byte[]]$Data,
        [Parameter(Mandatory=$false)] [string]$PolFile = "$env:SystemRoot\System32\GroupPolicy\Machine\Registry.pol"
    )

    # 确保目录存在
    $polDir = Split-Path -Parent $PolFile
    [void][System.IO.Directory]::CreateDirectory($polDir)

    # 读取现有内容，先删除同名记录
    $bytes = Get-RegPolContent -PolFile $PolFile
    $bytes = Remove-RegPolRecord -Bytes $bytes -Key $Key -ValueName $ValueName

    # 构建新记录：[ key\0 ; valueName\0 ; type(4B) ; size(4B) ; data ]
    $keyBytes  = [System.Text.Encoding]::Unicode.GetBytes($Key       + [char]0)
    $valBytes  = [System.Text.Encoding]::Unicode.GetBytes($ValueName + [char]0)
    $typeBytes = [BitConverter]::GetBytes($Type)
    $sizeBytes = [BitConverter]::GetBytes([uint32]$Data.Length)
    $open      = [byte[]](0x5B,0x00)
    $semi      = [byte[]](0x3B,0x00)
    $close     = [byte[]](0x5D,0x00)
    $entry     = $open + $keyBytes + $semi + $valBytes + $semi + $typeBytes + $semi + $sizeBytes + $semi + $Data + $close

    $newBytes = New-Object byte[] ($bytes.Length + $entry.Length)
    [Array]::Copy($bytes,  $newBytes, $bytes.Length)
    [Array]::Copy($entry, 0, $newBytes, $bytes.Length, $entry.Length)

    [System.IO.File]::WriteAllBytes($PolFile, $newBytes)
}

# dot-source 加载时无需 Export-ModuleMember
