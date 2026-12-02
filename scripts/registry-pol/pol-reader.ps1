#Requires -Version 5.1
<#
.SYNOPSIS
    Registry.pol 读取模块
.DESCRIPTION
    读取组策略 Registry.pol 文件的字节内容；文件不存在时返回标准头（8 字节）
.NOTES
    独立可重用模块，供 usb-redirection 等策略脚本调用
#>

function Get-RegPolContent {
    <#
    .SYNOPSIS
        读取 Registry.pol 文件内容
    .PARAMETER PolFile
        pol 文件路径，默认为系统组策略路径
    .EXAMPLE
        $bytes = Get-RegPolContent
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$false)]
        [string]$PolFile = "$env:SystemRoot\System32\GroupPolicy\Machine\Registry.pol"
    )

    $header = [byte[]](0x50,0x52,0x65,0x67,0x01,0x00,0x00,0x00)
    if (Test-Path $PolFile) {
        return [System.IO.File]::ReadAllBytes($PolFile)
    }
    return $header
}

function Read-RegPolRecords {
    <#
    .SYNOPSIS
        读取 Registry.pol 记录及其字节范围
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory=$true)] [byte[]]$Bytes)

    $stream = [IO.MemoryStream]::new($Bytes, $false)
    $reader = [IO.BinaryReader]::new($stream, [Text.Encoding]::Unicode)
    $records = [Collections.Generic.List[object]]::new()
    try {
        if ($stream.Length -lt 8 -or $reader.ReadUInt32() -ne 0x67655250 -or $reader.ReadUInt32() -ne 1) {
            throw 'Registry.pol 文件头无效'
        }
        while ($stream.Position -lt $stream.Length) {
            $start = $stream.Position
            if ($reader.ReadUInt16() -ne 0x5B) { throw "Registry.pol 记录开头无效（偏移 $start）" }

            $key = Read-RegPolString -Reader $reader
            $valueName = Read-RegPolString -Reader $reader
            $type = $reader.ReadUInt32()
            if ($reader.ReadUInt16() -ne 0x3B) { throw "Registry.pol 类型分隔符无效（偏移 $start）" }
            $size = $reader.ReadUInt32()
            if ($reader.ReadUInt16() -ne 0x3B -or $size -gt ($stream.Length - $stream.Position - 2)) {
                throw "Registry.pol 数据长度无效（偏移 $start）"
            }
            $stream.Position += $size
            if ($reader.ReadUInt16() -ne 0x5D) { throw "Registry.pol 记录结尾无效（偏移 $start）" }

            $records.Add([pscustomobject]@{
                Key = $key
                ValueName = $valueName
                Type = $type
                Size = $size
                Offset = [int]$start
                Length = [int]($stream.Position - $start)
            })
        }
        return ,($records.ToArray())
    }
    finally {
        $reader.Dispose()
    }
}

function Read-RegPolString {
    param([IO.BinaryReader]$Reader)

    $text = [Text.StringBuilder]::new()
    while (($codeUnit = $Reader.ReadUInt16()) -ne 0) {
        [void]$text.Append([char]$codeUnit)
    }
    if ($Reader.ReadUInt16() -ne 0x3B) { throw 'Registry.pol 字符串分隔符无效' }
    return $text.ToString()
}
