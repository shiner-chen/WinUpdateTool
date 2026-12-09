#Requires -Version 5.1

function Test-SupportedHardware {
    param($Dmi, [hashtable]$Products)

    $names = @('adlink') + @($Products.Keys | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
    foreach ($field in 'BIOSVendor', 'BIOSVersion', 'SystemManufacturer', 'SystemProductName', 'SystemVersion') {
        $value = if ($Dmi -is [System.Collections.IDictionary]) { $Dmi[$field] }
            elseif ($null -ne $Dmi -and ($property = $Dmi.PSObject.Properties[$field])) { $property.Value }
        foreach ($text in $value) {
            foreach ($name in $names) {
                if (([string]$text).IndexOf($name, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
            }
        }
    }
    return $false
}

function Assert-SupportedHardware {
    param([string]$ProductFile)

    try {
        $dmi = Get-ItemProperty -LiteralPath 'HKLM:\HARDWARE\DESCRIPTION\System\BIOS' -ErrorAction Stop
        if (Test-SupportedHardware -Dmi $dmi -Products @{}) { return }
        $products = Import-PowerShellDataFile -LiteralPath $ProductFile -ErrorAction Stop
        if (Test-SupportedHardware -Dmi $dmi -Products $products) { return }
    } catch {
        # Missing firmware data or an unreadable model list cannot grant access.
    }
    throw '本软件不支持该硬件平台，请与Alink售后团队联系。'
}

if ($MyInvocation.InvocationName -ne '.') {
    . (Join-Path $PSScriptRoot 'json-output.ps1')
    try {
        Assert-SupportedHardware -ProductFile (Join-Path $PSScriptRoot '..\..\支持产品.psd1')
        Write-JsonOutput -Success $true -Message '硬件平台受支持。'
    } catch {
        Write-JsonError -ErrorCode 'UNSUPPORTED_HARDWARE' -Message $_.Exception.Message
        exit 1
    }
}
