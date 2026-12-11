function New-HealthResult($status, $message, $detail, $source, $sourceStatus = 'read') {
    @{ status = $status; message = $message; detail = $detail; source = $source; source_status = $sourceStatus }
}

function Get-HealthDeviceStatus($devices) {
    if (@($devices | Where-Object code -in 10,28,31,37,39,43).Count) { return 'error' }
    if (@($devices | Where-Object code -notin 0,22).Count) { return 'warning' }
    'pass'
}

function Get-HealthDiskStatus($disks) {
    if (@($disks | Where-Object { $_.smart -eq $false -or $_.health -eq 'Unhealthy' -or $_.critical_warning -gt 0 }).Count) { return 'error' }
    if (@($disks | Where-Object { $_.health -eq 'Warning' -or $_.media_errors -gt 0 -or $_.pending_sectors -gt 0 -or $_.uncorrected -gt 0 -or $_.offline_uncorrectable_sectors -gt 0 -or $_.read_uncorrected -gt 0 -or $_.write_uncorrected -gt 0 -or ($null -ne $_.life_remaining_pct -and $_.life_remaining_pct -le 10) }).Count) { return 'warning' }
    if (!$disks.Count -or @($disks | Where-Object { $null -eq $_.smart }).Count) { return 'unknown' }
    'pass'
}

function Convert-HealthCounter($value, $scale = 1) {
    $parsed = [System.Numerics.BigInteger]::Zero
    if ([System.Numerics.BigInteger]::TryParse([string]$value,[ref]$parsed) -and $parsed.Sign -ge 0) { ($parsed * $scale).ToString() }
}

function Get-HealthEndurance($used) {
    if ($null -ne $used -and $used -ge 0 -and $used -lt 255) { [math]::Max(0,100 - $used) }
}

function Convert-MonitorHealthDisk($disk) {
    $entry = @{
        number = $disk.number; model = $disk.model; bus = $disk.bus_type; media_type = $disk.media_type
        health = $disk.health; firmware = $disk.firmware; size_bytes = $disk.size_bytes
        partition_style = $disk.partition_style; partitions = $disk.partitions; smart = $null
        smartctl_status = $disk.smartctl_status; smart_exit_status = $disk.smart_exit_status
        storage_status = $disk.storage_status; nvme_status = $disk.nvme_status; metric_sources = @{}
    }
    foreach ($metric in $disk.metrics.PSObject.Properties) {
        if ($null -ne $metric.Value.value) {
            $entry[$metric.Name] = $metric.Value.value
            $entry.metric_sources[$metric.Name] = $metric.Value.source
        }
    }
    $aliases = @{ power_cycles = 'power_cycle_count'; uncorrected = 'reported_uncorrected'; error_log_count = 'ata_errors' }
    foreach ($name in $aliases.Keys) {
        $metric = $aliases[$name]
        if ($entry.ContainsKey($metric)) { $entry[$name] = $entry[$metric] }
    }
    $entry.smart_source = $disk.smartctl_status
    if ($entry.predict_failure -eq $true -or $entry.critical_warning -gt 0) {
        $entry.smart = $false
        $entry.smart_source = if ($entry.predict_failure -eq $true) { $entry.metric_sources.predict_failure } else { $entry.metric_sources.critical_warning }
    } elseif ($entry.predict_failure -eq $false -or $null -ne $entry.critical_warning) {
        $entry.smart = $true
        $entry.smart_source = if ($entry.predict_failure -eq $false) { $entry.metric_sources.predict_failure } else { $entry.metric_sources.critical_warning }
    }
    $entry
}

function Read-SharedHealthStorage {
    $exe = Join-Path $PSScriptRoot '../../tools/sensors/adlink-sensors.exe'
    if (!(Test-Path -LiteralPath $exe -PathType Leaf)) { return }
    $info = [Diagnostics.ProcessStartInfo]::new($exe, 'storage-health')
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.Encoding]::UTF8
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    try {
        if (!$process.Start()) { return }
        $output = $process.StandardOutput.ReadToEndAsync()
        $errors = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit(27000)) {
            & (Join-Path $env:SystemRoot 'System32/taskkill.exe') /PID $process.Id /T /F 2>$null | Out-Null
            return @{ status = 'timeout'; disks = @() }
        }
        if ($process.ExitCode -eq 3) { return @{ status = 'timeout'; disks = @() } }
        if ($process.ExitCode -ne 0) { return }
        $data = $output.Result | ConvertFrom-Json -ErrorAction Stop
        if ($data.disks.Count) {
            return @{ disks = @($data.disks | ForEach-Object { Convert-MonitorHealthDisk $_ }); sources = $data.sources }
        }
    } catch { return }
    finally { $process.Dispose() }
}

function Get-HealthDiskReadings {
    $tools = Join-Path $PSScriptRoot '..\..\tools\smartmontools'
    $exe = Join-Path $tools 'smartctl.exe'
    $db = Join-Path $tools 'drivedb.h'
    foreach ($disk in (Get-Disk -ErrorAction Stop)) {
        $entry = @{
            number = $disk.Number; model = $disk.FriendlyName; firmware = $disk.FirmwareVersion
            bus = [string]$disk.BusType; health = [string]$disk.HealthStatus; size_bytes = [string]$disk.Size
            partition_style = [string]$disk.PartitionStyle; partitions = $disk.NumberOfPartitions
            smart = $null; smart_source = '无法读取'; life_remaining_pct = $null; media_errors = $null
            pending_sectors = $null; uncorrected = $null; critical_warning = $null
        }
        if (Test-Path -LiteralPath $exe -PathType Leaf) {
            try {
                $raw = & $exe '--all' '--json=v' '--log=devstat' '--nocheck=standby,0' '-B' $db "/dev/pd$($disk.Number)" 2>$null
                $data = ($raw -join "`n") | ConvertFrom-Json -ErrorAction Stop
                $entry.smart = $data.smart_status.passed
                $entry.smart_source = if ($data.smart_support.available -eq $false) { '设备未提供 SMART' } elseif ($null -eq $entry.smart) { '权限不足、设备待机或控制器未透传，详见采集器状态' } else { 'smartctl' }
                $entry.smart_exit_status = $data.smartctl.exit_status
                $entry.firmware = if ($data.firmware_version) { $data.firmware_version } else { $entry.firmware }
                $entry.temperature_c = $data.temperature.current
                $entry.power_on_hours = $data.power_on_time.hours
                $entry.power_cycles = $data.power_cycle_count
                $entry.life_remaining_pct = Get-HealthEndurance $data.endurance_used.current_percent
                $entry.trim_supported = $data.trim.supported
                $nvme = $data.nvme_smart_health_information_log
                if ($nvme) {
                    $entry.critical_warning = $nvme.critical_warning
                    $entry.spare_pct = $nvme.available_spare
                    $entry.life_remaining_pct = Get-HealthEndurance $nvme.percentage_used
                    $entry.bytes_read = Convert-HealthCounter $(if ($nvme.data_units_read_s) { $nvme.data_units_read_s } else { $nvme.data_units_read }) 512000
                    $entry.bytes_written = Convert-HealthCounter $(if ($nvme.data_units_written_s) { $nvme.data_units_written_s } else { $nvme.data_units_written }) 512000
                    $entry.media_errors = Convert-HealthCounter $(if ($nvme.media_errors_s) { $nvme.media_errors_s } else { $nvme.media_errors })
                    $entry.unsafe_shutdowns = Convert-HealthCounter $(if ($nvme.unsafe_shutdowns_s) { $nvme.unsafe_shutdowns_s } else { $nvme.unsafe_shutdowns })
                } else {
                    $entry.estimated_spare_pct = $data.spare_available.current_percent
                    $ata = @{}
                    foreach ($attribute in $data.ata_smart_attributes.table) { $ata[$attribute.name] = $attribute.raw.value }
                    $entry.bytes_read = Convert-HealthCounter $ata['Lifetime_Reads_GiB'] 1073741824
                    $entry.bytes_written = Convert-HealthCounter $ata['Lifetime_Writes_GiB'] 1073741824
                    $entry.pending_sectors = Convert-HealthCounter $ata['Current_Pending_Sector']
                    $entry.uncorrected = Convert-HealthCounter $ata['Reported_Uncorrect']
                    $entry.unsafe_shutdowns = Convert-HealthCounter $ata['Unexpect_Power_Loss_Ct']
                    $entry.retired_blocks = Convert-HealthCounter $ata['Retired_Block_Count']
                    $entry.error_log_count = $data.ata_smart_error_log.summary.count
                }
            } catch { $entry.smart_source = 'smartctl 输出无法读取' }
        } else { $entry.smart_source = '缺少随包 smartctl' }
        $entry
    }
}

function Get-HealthActivationStatus($edition, $products) {
    $namePattern = '^Windows\(R\),\s*' + [regex]::Escape([string]$edition) + '\s+edition$'
    $licenses = @(if ($edition) { $products | Where-Object { !$_.LicenseIsAddon -and ($_.LicenseFamily -eq $edition -or $_.Name -match $namePattern) } })
    $status = if (@($licenses | Where-Object LicenseStatus -eq 1).Count) { 'pass' }
              elseif (@($licenses | Where-Object { $null -ne $_.LicenseStatus }).Count) { 'warning' }
              else { 'unknown' }
    $message = switch ($status) { pass { '当前 Windows 版本已激活。' } warning { '当前 Windows 版本未报告有效激活。' } default { '未读取到当前 Windows 版本的授权状态。' } }
    New-HealthResult $status $message @{ edition = $edition; licenses = @($licenses | Select-Object Name,Description,LicenseStatus) } 'Windows 注册表 / SoftwareLicensingProduct'
}

function Invoke-HealthCheck($id) {
    switch ($id) {
        'devices' {
            $devices = @(Get-CimInstance Win32_PnPEntity -Filter 'ConfigManagerErrorCode != 0' -OperationTimeoutSec 8 | ForEach-Object {
                @{ name = $_.Name; class = $_.PNPClass; code = [int]$_.ConfigManagerErrorCode; meaning = switch ($_.ConfigManagerErrorCode) { 22 { '已禁用' } 28 { '缺少驱动' } 10 { '无法启动' } default { '设备管理器报告问题' } } }
            })
            New-HealthResult (Get-HealthDeviceStatus $devices) '检查设备管理器问题码。' @{ devices = $devices } 'Win32_PnPEntity'
        }
        'bios' {
            $bios = Get-CimInstance Win32_BIOS -OperationTimeoutSec 8 | Select-Object -First 1
            $board = Get-CimInstance Win32_BaseBoard -OperationTimeoutSec 8 | Select-Object -First 1
            if (!$bios.SMBIOSBIOSVersion) { return New-HealthResult unknown '固件未提供 BIOS 版本。' @{} 'Win32_BIOS' unavailable }
            $date = if ($bios.ReleaseDate) { $bios.ReleaseDate.ToString('yyyy-MM-dd') }
            $ageDays = if ($bios.ReleaseDate -and $bios.ReleaseDate -le (Get-Date)) { [int]((Get-Date) - $bios.ReleaseDate).TotalDays }
            New-HealthResult pass '已读取 BIOS 版本，版本新旧需对照对应机型。' @{ version = $bios.SMBIOSBIOSVersion; vendor = $bios.Manufacturer; board = $board.Product; released = $date; age_days = $ageDays } 'Win32_BIOS / Win32_BaseBoard'
        }
        'tpm' {
            $chip = Get-Tpm -ErrorAction Stop
            if (!$chip.TpmPresent) { return New-HealthResult warning 'Windows 未检测到 TPM。' @{} 'Get-Tpm' }
            $spec = Get-CimInstance -Namespace root/cimv2/Security/MicrosoftTpm -ClassName Win32_Tpm -OperationTimeoutSec 5 -ErrorAction SilentlyContinue | Select-Object -First 1
            $status = if ($chip.TpmReady) { 'pass' } else { 'warning' }
            New-HealthResult $status $(if ($chip.TpmReady) { 'TPM 已就绪。' } else { 'TPM 尚未就绪。' }) @{ spec = $spec.SpecVersion; vendor = $chip.ManufacturerIdTxt; firmware = $chip.ManufacturerVersion; enabled = $chip.TpmEnabled; activated = $chip.TpmActivated; ready = $chip.TpmReady } 'Get-Tpm / Win32_Tpm'
        }
        'secure_boot' {
            try { $enabled = Confirm-SecureBootUEFI -ErrorAction Stop }
            catch {
                $firmware = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control' -ErrorAction SilentlyContinue).PEFirmwareType
                if ($firmware -eq 1) { return New-HealthResult not_applicable '旧式 BIOS 启动不支持 Secure Boot。' @{} 'Windows 固件类型' }
                throw
            }
            $servicing = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\Servicing' -ErrorAction SilentlyContinue
            $status = if (!$enabled -or $servicing.UEFICA2023Error) { 'warning' } else { 'pass' }
            New-HealthResult $status $(if ($enabled) { 'Secure Boot 已启用。' } else { 'Secure Boot 已关闭。' }) @{ enabled = $enabled; uefi_ca_2023 = $servicing.UEFICA2023Status; servicing_error = $servicing.UEFICA2023Error } 'Confirm-SecureBootUEFI / Windows 注册表'
        }
        'microcode' {
            $rows = @(Get-ChildItem -LiteralPath 'HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor' | ForEach-Object {
                $cpu = Get-ItemProperty -LiteralPath $_.PSPath
                $raw = $cpu.'Update Revision'
                $revision = if ($raw -is [byte[]] -and $raw.Length -ge 8) {
                    $low = [BitConverter]::ToUInt32($raw,0)
                    $high = [BitConverter]::ToUInt32($raw,4)
                    if ($cpu.VendorIdentifier -eq 'GenuineIntel' -and $high) { '0x{0:X}' -f $high }
                    elseif ($cpu.VendorIdentifier -eq 'AuthenticAMD' -and $low) { '0x{0:X}' -f $low }
                }
                @{ name = ([string]$cpu.ProcessorNameString).Trim(); vendor = $cpu.VendorIdentifier; identifier = $cpu.Identifier; revision = $revision }
            } | Group-Object { "$($_.vendor) $($_.identifier) $($_.revision)" } | ForEach-Object { $_.Group[0] })
            $status = if (@($rows | Where-Object revision).Count) { 'pass' } else { 'unknown' }
            New-HealthResult $status '微码版本需对照处理器与固件基准。' @{ processors = $rows } 'Windows 处理器注册表'
        }
        'memory' {
            $memory = @(Get-CimInstance Win32_PhysicalMemory -OperationTimeoutSec 8 | ForEach-Object {
                @{ slot = $_.DeviceLocator; bank = $_.BankLabel; capacity_bytes = [string]$_.Capacity; type = $_.SMBIOSMemoryType; configured_mts = $_.ConfiguredClockSpeed; rated_mts = $_.Speed }
            })
            $status = if ($memory.Count) { 'pass' } else { 'unknown' }
            New-HealthResult $status '已读取内存配置。通道和 XMP/EXPO 需平台证据确认。' @{ modules = $memory; channel_mode = $null; xmp_expo = $null } 'Win32_PhysicalMemory'
        }
        'rebar' {
            $gpus = @(Get-CimInstance Win32_VideoController -OperationTimeoutSec 8 | Where-Object PNPDeviceID -like 'PCI\*')
            if (!$gpus.Count) { return New-HealthResult not_applicable '未检测到 PCI 显示设备。' @{} 'Win32_VideoController' }
            $possible = @($gpus | Where-Object { $_.Name -notmatch 'Intel.*(?:UHD|HD Graphics|Iris)|^AMD Radeon(?:\(TM\))? Graphics$' })
            if (!$possible.Count) { return New-HealthResult not_applicable '已识别的显卡为集成显卡。' @{} 'Win32_VideoController' }
            $devices = @(Get-CimInstance Win32_PnPEntity -Filter "PNPClass='Display'" -OperationTimeoutSec 5)
            $details = @(foreach ($gpu in $possible) {
                $device = $devices | Where-Object PNPDeviceID -eq $gpu.PNPDeviceID | Select-Object -First 1
                $resources = if ($device) { @(Get-CimAssociatedInstance -InputObject $device -Association Win32_PnPAllocatedResource -ResultClassName Win32_DeviceMemoryAddress -OperationTimeoutSec 5 -ErrorAction SilentlyContinue) }
                $ranges = @($resources | Where-Object { $_.EndingAddress -ge $_.StartingAddress } | ForEach-Object { ([decimal]$_.EndingAddress) - [decimal]$_.StartingAddress + 1 })
                $largest = if ($ranges.Count) { ($ranges | Measure-Object -Maximum).Maximum }
                @{ name = $gpu.Name; largest_mapped_bytes = if ($null -ne $largest) { [string]$largest }; enabled = $null }
            })
            New-HealthResult unknown 'PCI 内存窗口仅供参考，缺少可确认 ReBAR 状态的数据。' @{ adapters = $details } 'Win32_VideoController / PCI 分配资源' partial
        }
        'activation' {
            $edition = Get-ItemPropertyValue -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name EditionID
            $products = @(Get-CimInstance SoftwareLicensingProduct -Filter "ApplicationID='55c92734-d682-4d71-983e-d6ec3f16059f' AND PartialProductKey IS NOT NULL" -OperationTimeoutSec 8)
            Get-HealthActivationStatus $edition $products
        }
        'smart' {

            $shared = Read-SharedHealthStorage
            if ($shared.status -eq 'timeout') {
                return New-HealthResult unknown '存储采集超时。' @{ disks = @() } 'Windows 存储可靠性 / NVMe / smartctl' timeout
            }
            $disks = if ($shared) { $shared.disks } else { @(Get-HealthDiskReadings) }
            $disks = @($disks | Where-Object { $null -ne $_ })
            $detail = @{ disks = $disks }
            if ($shared.sources) { $detail.sources = $shared.sources }
            $source = if ($shared) { 'Windows 存储可靠性 / NVMe / smartctl' } else { 'Get-Disk / smartctl' }
            $sourceStatus = if (!$disks.Count) { 'unavailable' } elseif (@($disks | Where-Object { $null -eq $_.smart }).Count) { 'partial' } else { 'read' }
            New-HealthResult (Get-HealthDiskStatus $disks) '检查逐盘 SMART 状态、寿命和错误计数。' $detail $source $sourceStatus
        }
        'cpu_idle' { Get-HealthCpuIdle }
        'disk_space' {
            $volume = [IO.DriveInfo]::new($env:SystemDrive)
            if (!$volume.IsReady) { return New-HealthResult unknown '系统卷空间无法读取。' @{} 'Windows 卷空间' unavailable }
            $free = $volume.AvailableFreeSpace
            $total = $volume.TotalSize
            $threshold = 10GB
            New-HealthResult $(if ($free -lt $threshold) { 'warning' } else { 'pass' }) $(if ($free -lt $threshold) { '系统盘低于 10 GiB，请先释放空间再安装大型更新。' } else { '系统盘空间达到巡检门限。' }) @{ volume = $volume.Name; free_bytes = [string]$free; total_bytes = [string]$total; threshold_bytes = [string]$threshold; free_pct = [math]::Round(100*$free/$total,1) } 'Windows 卷空间'
        }
        'stability' {
            $end = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            $raw = & (Join-Path $PSScriptRoot '../diagnostic/events.ps1') -StartUtc ($end-604800) -EndUtc $end -Channel System -Days 7
            $result = ($raw | Select-Object -Last 1) | ConvertFrom-Json
            $coverage = $result.data.sources | Select-Object -First 1
            if (!$result.success -or $coverage.status -notin 'read','empty','partial_history','limited','partial') { return New-HealthResult unknown '无法确认近 7 天的系统日志覆盖。' @{ days = 7; coverage = $coverage.status } 'Windows System 事件日志' unavailable }
            $candidates = @($result.data.events | Where-Object {
                ($_.event_id -in 41,6008,1001 -and $_.provider -match 'Kernel-Power|EventLog|WER-SystemErrorReporting|BugCheck') -or $_.provider -like '*WHEA*'
            } | Sort-Object occurred_at -Descending)
            $seen = @{}
            $events = @(foreach ($event in $candidates) {
                $key = if ($event.boot_key -and $event.event_id -in 41,6008,1001) { "boot:$($event.boot_key)" } else { "$($event.provider):$($event.event_id):$($event.occurred_at)" }
                if (!$seen.ContainsKey($key)) { $seen[$key] = $true; $event | Select-Object event_id,provider,occurred_at }
            })
            $events = @($events | Select-Object -First 20)
            $status = if ($events.Count) { 'warning' } elseif ($coverage.status -in 'read','empty') { 'pass' } else { 'unknown' }
            New-HealthResult $status $(if ($events.Count) { '近 7 天记录到异常关机、蓝屏或硬件相关事件。' } else { '在可读取的日志范围内未发现相关事件。' }) @{ days = 7; coverage = $coverage.status; events = $events } 'Windows System 事件日志' $coverage.status
        }
    }
}
