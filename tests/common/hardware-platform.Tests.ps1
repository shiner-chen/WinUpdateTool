function Assert-PlatformTestValue($Actual, $Expected) {
    if ($Actual -cne $Expected) { throw "Expected '$Expected', received '$Actual'." }
}

Describe 'ADLINK platform startup check' {
    It 'accepts a case-insensitive ADLINK substring in each of the five DMI fields' {
        . "$PSScriptRoot/../../scripts/common/hardware-platform.ps1"
        foreach ($field in 'BIOSVendor', 'BIOSVersion', 'SystemManufacturer', 'SystemProductName', 'SystemVersion') {
            $dmi = @{ BIOSVendor = ''; BIOSVersion = ''; SystemManufacturer = ''; SystemProductName = ''; SystemVersion = '' }
            $dmi[$field] = 'prefix AdLiNk suffix'
            Assert-PlatformTestValue (Test-SupportedHardware -Dmi $dmi -Products @{}) $true
        }
    }

    It 'accepts an embedded product name and trims accidental whitespace in a data-file key' {
        . "$PSScriptRoot/../../scripts/common/hardware-platform.ps1"
        Assert-PlatformTestValue (Test-SupportedHardware -Dmi @{ BIOSVersion = 'FJ_imb-m45h_2.01' } -Products @{ 'IMB-M45H ' = 1869 }) $true
    }

    It 'compares model names literally and ignores other registry fields and empty names' {
        . "$PSScriptRoot/../../scripts/common/hardware-platform.ps1"
        Assert-PlatformTestValue (Test-SupportedHardware -Dmi @{ BIOSVersion = 'IMB-C46H'; BaseBoardManufacturer = 'ADLINK' } -Products @{ 'IMB-C46?' = 2183; ' ' = 1 }) $false
        Assert-PlatformTestValue (Test-SupportedHardware -Dmi @{} -Products @{ 'IMB-C47' = 2184 }) $false
    }

    It 'uses the requested startup error when the DMI and the model list do not match' {
        . "$PSScriptRoot/../../scripts/common/hardware-platform.ps1"
        Mock Get-ItemProperty { [pscustomobject]@{ BIOSVendor = 'American Megatrends'; SystemManufacturer = 'O.E.M.' } }
        $result = try { Assert-SupportedHardware -ProductFile (Join-Path $TestDrive 'missing.psd1') } catch { $_.Exception.Message }
        Assert-PlatformTestValue ($result) '本软件不支持该硬件平台，请与Alink售后团队联系。'
    }
}
