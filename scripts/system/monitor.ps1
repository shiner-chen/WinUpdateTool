#Requires -Version 5.1
param([switch]$MonitorSampler, [switch]$StorageHealth)
. (Join-Path $PSScriptRoot '..\diagnostic\collector-common.ps1')

$sources = [Collections.Generic.List[hashtable]]::new()

function Read-MonitorCim {
    param([string]$Class, [string]$Namespace = 'root/cimv2')
    try {
        $rows = @(Get-CimInstance -ClassName $Class -Namespace $Namespace -OperationTimeoutSec 4)
        $sources.Add(@{ source = $Class; status = if ($rows.Count) { 'read' } else { 'unavailable' } })
        $rows
    } catch {
        $entry = Get-DiagnosticError $Class $_
        if ($_.Exception -is [Microsoft.Management.Infrastructure.CimException] -and
            [string]$_.Exception.NativeErrorCode -in 'NotSupported','InvalidNamespace','InvalidClass','NotFound') {
            $entry.status = 'unavailable'
        }
        $sources.Add($entry)
    }
}

function Set-MonitorMetric {
    param([hashtable]$Metrics, [string]$Name, $Value, [string]$Source)
    if ($null -ne $Value) { $Metrics[$Name] = @{ value = $Value; source = $Source } }
}

function Find-AtaRow {
    param($Rows, [string]$PnpId)
    if (-not $PnpId) { return }
    $matchingRows = @($Rows | Where-Object {
        ([string]$_.InstanceName -replace '_[0-9]+$','') -eq $PnpId
    })
    if ($matchingRows.Count -eq 1) { $matchingRows[0] }
}

function Add-AtaMetrics {
    param([hashtable]$Metrics, [byte[]]$Data, [bool]$IsHdd)
    if ($Data.Length -lt 362) { return }
    # ATA SMART raw fields are vendor-defined. Interpret the common HDD attributes only.
    if (-not $IsHdd) { return }
    $names = @{ 5 = 'reallocated_sectors'; 197 = 'pending_sectors'; 198 = 'offline_uncorrectable_sectors' }
    for ($offset = 2; $offset -lt 362; $offset += 12) {
        $id = [int]$Data[$offset]
        if (-not $names.ContainsKey($id) -or $Metrics.ContainsKey($names[$id])) { continue }
        $raw = [uint64]0
        for ($i = 0; $i -lt 6; $i++) {
            $raw = $raw -bor ([uint64]$Data[$offset + 5 + $i] -shl (8 * $i))
        }
        Set-MonitorMetric $Metrics $names[$id] $raw.ToString() 'ATA SMART'
    }
}

try {
    $sensors = @(if (!$StorageHealth) {
        foreach ($row in (Read-MonitorCim 'MSAcpi_ThermalZoneTemperature' 'root/wmi')) {
            if ($row.Active -eq $false -or $row.CurrentTemperature -le 0) { continue }
            $celsius = [math]::Round(($row.CurrentTemperature / 10) - 273.15, 1)
            if ($celsius -lt -80 -or $celsius -gt 200) { continue }
            $limit = if ($row.CriticalTripPoint -gt 0) { [math]::Round(($row.CriticalTripPoint / 10) - 273.15, 1) }
            if ($null -ne $limit -and ($limit -le 0 -or $limit -gt 200)) { $limit = $null }
            @{
                id = "acpi:$($row.InstanceName)"; name = $row.InstanceName; kind = 'temperature'
                value = $celsius; limit = $limit; source = 'ACPI 热区'
            }
        }
        foreach ($row in (Read-MonitorCim 'Win32_TemperatureProbe')) {
            if ($null -eq $row.CurrentReading -or $row.CurrentReading -eq 0) { continue }
            $celsius = $row.CurrentReading / 10
            if ($celsius -lt -80 -or $celsius -gt 200) { continue }
            @{
                id = "temperature:$($row.DeviceID)"; name = $row.Name; kind = 'temperature'
                value = $celsius; limit = $null; source = 'Win32_TemperatureProbe'
            }
        }
        foreach ($row in (Read-MonitorCim 'CIM_Tachometer')) {
            if ($null -eq $row.CurrentReading -or $row.CurrentReading -gt 100000) { continue }
            @{
                id = "fan:$($row.DeviceID)"; name = $row.Name; kind = 'fan'
                value = $row.CurrentReading; limit = $null; source = 'CIM_Tachometer'
            }
        }
        foreach ($row in (Read-MonitorCim 'Win32_VoltageProbe')) {
            if ($null -eq $row.CurrentReading -or $row.CurrentReading -le 0) { continue }
            $volts = $row.CurrentReading / 1000
            $identity = "$($row.Name) $($row.Description)"
            $nominal = if ($identity -match '(?i)(?:\+\s*|(?<![\d.+-]))(12|5|3[.,]3)\s*V\b') {
                [double]::Parse($Matches[1].Replace(',','.'), [Globalization.CultureInfo]::InvariantCulture)
            }
            @{
                id = "voltage:$($row.DeviceID)"; name = $row.Name; kind = 'voltage'
                value = $volts; nominal = $nominal; source = 'Win32_VoltageProbe'
            }
        }
    })
    $physical = @(Read-MonitorCim 'MSFT_PhysicalDisk' 'root/Microsoft/Windows/Storage')
    $diskNumbers = @(Read-MonitorCim 'MSFT_Disk' 'root/Microsoft/Windows/Storage')
    $pnp = @(Read-MonitorCim 'Win32_DiskDrive')
    if (-not $MonitorSampler -or $StorageHealth) {
        $ataStatus = @(Read-MonitorCim 'MSStorageDriver_FailurePredictStatus' 'root/wmi')
        $ataData = @(Read-MonitorCim 'MSStorageDriver_FailurePredictData' 'root/wmi')
    }
    $busNames = @{ 1='SCSI'; 3='ATA'; 7='USB'; 8='RAID'; 10='SAS'; 11='SATA'; 14='虚拟磁盘'; 15='文件虚拟磁盘'; 16='存储空间'; 17='NVMe' }
    $healthNames = @{ 0='healthy'; 1='warning'; 2='unhealthy' }
    $mediaNames = @{ 3='HDD'; 4='SSD'; 5='SCM' }
    $disks = @(
        foreach ($disk in $physical) {
            $bus = $busNames[[int]$disk.BusType]
            $media = $mediaNames[[int]$disk.MediaType]
            $health = $healthNames[[int]$disk.HealthStatus]
            $serial = ([string]$disk.SerialNumber).Trim()
            $id = ([string]$disk.UniqueId).Trim()
            $mapped = @($diskNumbers | Where-Object {
                ($id -and $id -eq ([string]$_.UniqueId).Trim()) -or
                ($serial -and $serial -eq ([string]$_.SerialNumber).Trim())
            })
            $number = if ($mapped.Count -eq 1) { $mapped[0].Number }
            $metrics = @{}
            $storageStatus = 'unavailable'
            if ($StorageHealth -or -not $MonitorSampler -or $bus -eq 'NVMe' -or $media -eq 'SSD') {
                try {
                    $counter = $disk | Get-StorageReliabilityCounter | Select-Object -First 1
                    if ($null -ne $counter) {
                        if ($counter.Temperature -ne 0) {
                            Set-MonitorMetric $metrics 'temperature_c' $counter.Temperature 'Windows 存储可靠性'
                        }
                        if ($media -eq 'SSD' -and $counter.Wear -gt 0) {
                            Set-MonitorMetric $metrics 'life_remaining_pct' ([math]::Max(0, 100 - [int]$counter.Wear)) 'Windows 存储可靠性'
                        }
                        Set-MonitorMetric $metrics 'power_on_hours' $counter.PowerOnHours 'Windows 存储可靠性'
                        Set-MonitorMetric $metrics 'read_uncorrected' $counter.ReadErrorsUncorrected 'Windows 存储可靠性'
                        Set-MonitorMetric $metrics 'write_uncorrected' $counter.WriteErrorsUncorrected 'Windows 存储可靠性'
                        if ($metrics.Count) { $storageStatus = 'read' }
                    }
                } catch {
                    $status = Get-DiagnosticError 'Windows 存储可靠性' $_
                    $storageStatus = $status.status
                }
            }
            if (($StorageHealth -or -not $MonitorSampler) -and $bus -in 'ATA','SATA' -and $null -ne $number) {
                $device = $pnp | Where-Object Index -eq $number | Select-Object -First 1
                if ($device) {
                    $failure = Find-AtaRow $ataStatus $device.PNPDeviceID
                    if ($null -ne $failure) {
                        Set-MonitorMetric $metrics 'predict_failure' $failure.PredictFailure 'ATA SMART'
                    }
                    $data = Find-AtaRow $ataData $device.PNPDeviceID
                    if ($data) { Add-AtaMetrics $metrics $data.VendorSpecific ($media -eq 'HDD') }
                }
            }
            $result = @{
                id = [string]$disk.DeviceId; number = $number; model = $disk.FriendlyName
                bus_type = if ($bus) { $bus } else { '未知总线' }
                media_type = if ($media) { $media } else { '未知介质' }
                health = if ($health) { $health } else { 'unknown' }
                storage_status = $storageStatus; metrics = $metrics
            }
            if ($StorageHealth) {
                $result.size_bytes = [string]$disk.Size
                $result.firmware = $disk.FirmwareVersion
                if ($mapped.Count -eq 1) {
                    $result.partition_style = switch ([string]$mapped[0].PartitionStyle) {
                        '0' { 'RAW' }
                        '1' { 'MBR' }
                        '2' { 'GPT' }
                        default { $_ }
                    }
                    $result.partitions = $mapped[0].NumberOfPartitions
                }
            }
            if ($MonitorSampler) {
                $identity = if ($id) { $id } elseif ($serial) { "$($disk.FriendlyName):$serial" }
                if ($identity) {
                    $hash = [Security.Cryptography.SHA256]::Create()
                    try {
                        $result.monitor_id = [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($identity))).Replace('-', '').ToLowerInvariant()
                    } finally { $hash.Dispose() }
                }
            }
            $result
        }
    )
    Write-JsonOutput -Success $true -Message '系统监测已采集' -Data @{ sensors = $sensors; disks = $disks; sources = $sources.ToArray() }
} catch {
    Write-JsonError -ErrorCode 'MONITOR_FAILED' -Message $_.Exception.Message
    exit 1
}
