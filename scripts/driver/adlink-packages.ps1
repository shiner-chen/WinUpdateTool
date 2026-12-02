#Requires -Version 5.1
param([string]$Model, [ValidateSet('Windows 10', 'Windows 11')][string]$Windows)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\common\json-output.ps1')

try {
    $models = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '..\..\支持产品.psd1')
    if (-not $Model) {
        $board = Get-CimInstance -ClassName Win32_BaseBoard | Select-Object -First 1
        $system = Get-CimInstance -ClassName Win32_ComputerSystem | Select-Object -First 1
        $detected = @($board.Product, $system.Model)
        $Model = $detected | Where-Object { $_ -and $models.ContainsKey($_.Trim()) } | Select-Object -First 1
        if ($Model) { $Model = $Model.Trim() }
    }
    if (-not $Windows) {
        $build = [int](Get-ItemPropertyValue -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name CurrentBuildNumber)
        if ($build -lt 10240) { throw '请选择目录对应的 Windows 10 或 Windows 11。' }
        $Windows = if ($build -ge 22000) { 'Windows 11' } else { 'Windows 10' }
    }
    $options = @($models.Keys | Sort-Object)
    if (-not $Model) {
        Write-JsonOutput -Success $true -Message '未能自动匹配本机型号。请从下拉框选择要查询的 ADLINK 型号，再点击「查询官网目录」。' -Data @{
            models = $options; model = $null; windows = $Windows; packages = @()
        }
        return
    }
    if (-not $models.ContainsKey($Model)) { throw '所选型号没有已配置的 ADLINK 驱动目录。' }

    $id = [int]$models[$Model]
    $origin = 'https://www.adlinktech.com.cn'
    $catalog = "$origin/Products/DownloadSoftwareDriver.aspx?lang=zh_cn&pdNo=$id&kind=DR"
    $session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    $html = (Invoke-WebRequest -Uri $catalog -WebSession $session -UseBasicParsing -TimeoutSec 25).Content
    $select = [regex]::Match($html, '(?is)<select\b[^>]*\bid\s*=\s*["'']CPContens_DropDownList1["''][^>]*>(.*?)</select>')
    if (-not $select.Success) { throw 'ADLINK 官网未返回可识别的操作系统分类。' }
    $categories = @(
        foreach ($option in [regex]::Matches($select.Groups[1].Value, '(?i)<option\b[^>]*\bvalue\s*=\s*["'']([^"'']+)["'']')) {
            $category = [Net.WebUtility]::HtmlDecode($option.Groups[1].Value).Trim()
            if ($category -in $Windows, 'Windows 10\11', 'All') { $category }
        }
    )
    $packages = @{}
    foreach ($category in ($categories | Select-Object -Unique)) {
        $encoded = [uri]::EscapeDataString($category)
        $url = "$origin/Products/DownloadSoftData.ashx?pdNo=$id&kind=DR&OS=$encoded&lang=zh_cn&MainCategory="
        $content = (Invoke-WebRequest -Uri $url -WebSession $session -UseBasicParsing -TimeoutSec 25).Content
        if ([string]::IsNullOrWhiteSpace($content)) { continue }
        $items = ConvertFrom-Json -InputObject $content
        foreach ($item in $items) {
            $itemId = 0
            if (-not [int]::TryParse([string]$item.ID, [ref]$itemId) -or $itemId -le 0) {
                throw 'ADLINK 官网驱动目录返回了无效的包编号。'
            }
            $packages[$itemId] = @{
                id = $itemId
                name = [Net.WebUtility]::HtmlDecode([string]$item.Description).Trim()
                version = ([string]$item.SoftwareVersion).Trim()
                category = [string]$item.DriverType
                size_bytes = [long]$item.FileSize
                windows = $category
            }
        }
    }

    Write-JsonOutput -Success $true -Message "找到 $($packages.Count) 个官网驱动包。" -Data @{
        models = $options; model = $Model; windows = $Windows
        catalog_url = $catalog
        packages = @($packages.Values | Sort-Object { $_.category }, { $_.name })
    }
} catch {
    Write-JsonError -Message $_.Exception.Message -ErrorCode 'DRIVER_CATALOG_FAILED'
    exit 1
}
