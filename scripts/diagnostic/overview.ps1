#Requires -Version 5.1
. (Join-Path $PSScriptRoot 'collector-common.ps1')
$machine = @{}
$sources = @(foreach ($name in 'Win32_OperatingSystem','Win32_ComputerSystem','Win32_BaseBoard','Win32_BIOS','Win32_Processor') {
    try {
        $row = Get-CimInstance $name -OperationTimeoutSec 8 | Select-Object -First 1
        switch ($name) {
            'Win32_OperatingSystem' {
                $machine.windows = $row.Caption
                $machine.build = $row.BuildNumber
                $machine.architecture = $row.OSArchitecture
                $machine.last_boot = ConvertTo-DiagnosticTime $row.LastBootUpTime
            }
            'Win32_ComputerSystem' {
                $machine.model = $row.Model
                $machine.manufacturer = $row.Manufacturer
                $machine.memory_bytes = $row.TotalPhysicalMemory
            }
            'Win32_BaseBoard' { $machine.board = $row.Product }
            'Win32_BIOS' { $machine.bios = $row.SMBIOSBIOSVersion }
            'Win32_Processor' { $machine.cpu = $row.Name }
        }
        @{ source = $name; status = 'read' }
    } catch { Get-DiagnosticError $name $_ }
})
try {
    $path = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $version = Get-ItemProperty -LiteralPath $path
    if ($version.PSObject.Properties['UBR']) { $machine.build_revision = $version.UBR }
    if ($version.PSObject.Properties['DisplayVersion']) { $machine.windows_release = $version.DisplayVersion }
    $sources += @{ source = 'WindowsVersion'; status = 'read' }
} catch { $sources += Get-DiagnosticError 'WindowsVersion' $_ }
try {
    $drive = [IO.DriveInfo]::new($env:SystemDrive)
    $machine.disk = @{ name = $drive.Name; free_bytes = $drive.AvailableFreeSpace; total_bytes = $drive.TotalSize }
    $sources += @{ source = 'system_disk'; status = 'read' }
} catch { $sources += Get-DiagnosticError 'system_disk' $_ }
Write-JsonOutput -Success $true -Message '系统概况已读取。' -Data @{ machine = $machine; sources = $sources }
