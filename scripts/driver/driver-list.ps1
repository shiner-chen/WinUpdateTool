#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\common\json-output.ps1')
try {
    $drivers = @(Get-CimInstance -ClassName Win32_PnPSignedDriver |
        Where-Object { $_.InfName -match '^oem[0-9]+\.inf$' } |
        Sort-Object DeviceName, InfName |
        ForEach-Object {
            @{
                name = if ($_.DeviceName) { $_.DeviceName } else { $_.InfName }
                provider = $_.DriverProviderName
                version = $_.DriverVersion
                inf_name = $_.InfName
            }
        })
    Write-JsonOutput -Success $true -Message "找到 $($drivers.Count) 条使用第三方驱动的设备记录。" -Data @{ drivers = $drivers }
} catch {
    Write-JsonError -Message $_.Exception.Message -ErrorCode 'DRIVER_QUERY_FAILED'
    exit 1
}
