#Requires -Version 5.1
. (Join-Path $PSScriptRoot 'collector-common.ps1')

$hardware = @{}
$classes = @(
    @{ key = 'disks'; name = 'Win32_DiskDrive'; properties = @('Model', 'InterfaceType', 'Size', 'FirmwareRevision', 'PNPDeviceID') }
    @{ key = 'network_adapters'; name = 'Win32_NetworkAdapter'; properties = @('Name', 'Manufacturer', 'PhysicalAdapter', 'NetEnabled', 'PNPDeviceID') }
    @{ key = 'graphics_adapters'; name = 'Win32_VideoController'; properties = @('Name', 'VideoProcessor', 'DriverVersion', 'PNPDeviceID') }
    @{ key = 'memory_modules'; name = 'Win32_PhysicalMemory'; properties = @('DeviceLocator', 'Manufacturer', 'PartNumber', 'Capacity', 'ConfiguredClockSpeed') }
)
$sources = @(foreach ($class in $classes) {
    try {
        $properties = $class.properties
        $hardware[$class.key] = @(Get-CimInstance -ClassName $class.name -OperationTimeoutSec 8 |
            Select-Object -Property $properties)
        @{ source = $class.name; status = 'read' }
    } catch { Get-DiagnosticError $class.name $_ }
})

$presentIds = $null
try {
    $presentIds = @{}
    $pciDevices = @{}
    $devices = Get-CimInstance -ClassName Win32_PnPEntity -Filter 'Present = TRUE' -OperationTimeoutSec 8
    foreach ($device in $devices) {
        if (!$device.PNPDeviceID) { continue }
        $presentIds[$device.PNPDeviceID] = $true
        if ($device.PNPDeviceID -notlike 'PCI\*') { continue }
        $pciDevices[$device.PNPDeviceID] = @{
            Name = $device.Name
            PNPDeviceID = $device.PNPDeviceID
            PNPClass = $device.PNPClass
            HardwareID = @($device.HardwareID)
            Service = $device.Service
            ConfigManagerErrorCode = $device.ConfigManagerErrorCode
        }
    }
    $hardware.pci_devices = @($pciDevices.Values | Sort-Object { $_.PNPDeviceID })
    $sources += @{ source = 'Win32_PnPEntity'; status = 'read' }
    if ($pciDevices.Count) {
        try {
            $propertyNames = @{
                DEVPKEY_Device_LocationInfo = 'LocationInfo'
                DEVPKEY_Device_LocationPaths = 'LocationPaths'
            }
            $locationErrors = @()
            Get-PnpDeviceProperty -InstanceId @($pciDevices.Keys) -KeyName @($propertyNames.Keys) `
                -ErrorAction SilentlyContinue -ErrorVariable +locationErrors | ForEach-Object {
                if ($null -ne $_.Data -and $pciDevices.ContainsKey($_.InstanceId)) {
                    $pciDevices[$_.InstanceId][$propertyNames[$_.KeyName]] = $_.Data
                }
            }
            $sources += @{ source = 'PCI location'; status = if ($locationErrors.Count) { 'partial' } else { 'read' } }
        } catch { $sources += Get-DiagnosticError 'PCI location' $_ }
    }
} catch {
    $presentIds = $null
    $sources += Get-DiagnosticError 'Win32_PnPEntity' $_
}

$drivers = $null
try {
    $drivers = @(Get-CimInstance -ClassName Win32_PnPSignedDriver -OperationTimeoutSec 8 |
        Where-Object { $null -eq $presentIds -or ($_.DeviceID -and $presentIds.ContainsKey($_.DeviceID)) } |
        Sort-Object DeviceName, DeviceID | ForEach-Object {
            @{
                name = if ($_.DeviceName) { $_.DeviceName } else { $_.DeviceID }
                device_id = $_.DeviceID
                device_class = $_.DeviceClass
                provider = $_.DriverProviderName
                version = $_.DriverVersion
                date = $(if ($_.DriverDate) { $_.DriverDate.ToString('yyyy-MM-dd') })
                inf_name = $_.InfName
                signed = $_.IsSigned
            }
        })
    foreach ($driver in $drivers) {
        if ($driver.device_id -and $hardware.ContainsKey('pci_devices') -and $pciDevices.ContainsKey($driver.device_id)) {
            $pciDevices[$driver.device_id].DriverVersion = $driver.version
        }
    }
    $sources += @{ source = 'Win32_PnPSignedDriver'; status = 'read' }
} catch { $sources += Get-DiagnosticError 'Win32_PnPSignedDriver' $_ }

Write-JsonOutput -Success $true -Message 'Hardware and driver inventory collected.' -Data @{
    hardware = $hardware; drivers = $drivers; sources = $sources
}
