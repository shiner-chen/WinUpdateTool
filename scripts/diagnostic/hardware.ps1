#Requires -Version 5.1
. (Join-Path $PSScriptRoot 'collector-common.ps1')

$hardware = @{}
$classes = @(
    @{ key = 'disks'; name = 'Win32_DiskDrive'; properties = @('Model', 'InterfaceType', 'Size') }
    @{ key = 'network_adapters'; name = 'Win32_NetworkAdapter'; properties = @('Name', 'Manufacturer', 'PhysicalAdapter', 'NetEnabled') }
    @{ key = 'graphics_adapters'; name = 'Win32_VideoController'; properties = @('Name', 'VideoProcessor', 'DriverVersion') }
)
$sources = @(foreach ($class in $classes) {
    try {
        $properties = $class.properties
        $hardware[$class.key] = @(Get-CimInstance -ClassName $class.name -OperationTimeoutSec 8 |
            Select-Object -Property $properties)
        @{ source = $class.name; status = 'read' }
    } catch { Get-DiagnosticError $class.name $_ }
})
Write-JsonOutput -Success $true -Message '硬件概况已读取。' -Data @{ hardware = $hardware; sources = $sources }
