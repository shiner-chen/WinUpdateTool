function Get-HealthSensorStatus {
    $tool = Join-Path $PSScriptRoot '../../tools/sensors'
    @{ helper = [IO.File]::Exists((Join-Path $tool 'adlink-sensors.exe'))
       installer = [IO.File]::Exists((Join-Path $tool 'PawnIO_setup.exe'))
       driver = $null -ne (Get-Service -Name PawnIO -ErrorAction SilentlyContinue) }
}

function Get-HealthCpuIdle {
    $sensor = Get-HealthSensorStatus
    if (!$sensor.helper) { return New-HealthResult unknown '缺少 LibreHardwareMonitor 传感器程序。' $sensor 'LibreHardwareMonitor' missing }
    $exe = Join-Path $PSScriptRoot '../../tools/sensors/adlink-sensors.exe'
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = [Diagnostics.ProcessStartInfo]::new($exe, 'sample-cpu')
    $process.StartInfo.UseShellExecute = $false
    $process.StartInfo.CreateNoWindow = $true
    $process.StartInfo.RedirectStandardOutput = $true
    $process.StartInfo.RedirectStandardError = $true
    try {
        $started = $process.Start(); if (!$started) { throw '无法启动传感器程序。' }
        $output = $process.StandardOutput.ReadToEndAsync()
        $errors = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit(14000)) { return New-HealthResult unknown '传感器读取超时。' $sensor 'LibreHardwareMonitor' timeout }
        if ($process.ExitCode) { throw $errors.Result }
        $data = $output.Result | ConvertFrom-Json
        $temperatures = @($data.temperatures | Where-Object { $null -ne $_ -and $_ -ge -20 -and $_ -le 125 })
        $loads = @($data.loads | Where-Object { $null -ne $_ -and $_ -ge 0 -and $_ -le 100 })
        $sensor.name = $data.sensor
        if ($loads.Count -lt 3 -or $temperatures.Count -lt 3) { return New-HealthResult unknown 'CPU 负载或温度有效样本不足。' $sensor 'GetSystemTimes / LibreHardwareMonitor' unavailable }
        $sensor.avg_load_pct = [math]::Round(($loads | Measure-Object -Average).Average,1)
        $sensor.max_load_pct = ($loads | Measure-Object -Maximum).Maximum
        $sensor.avg_temperature_c = [math]::Round(($temperatures | Measure-Object -Average).Average,1)
        $sensor.max_temperature_c = ($temperatures | Measure-Object -Maximum).Maximum
        if ($sensor.avg_load_pct -gt 15 -or $sensor.max_load_pct -gt 25) { return New-HealthResult unknown 'CPU 未处于空闲状态，请关闭后台负载后重试。' $sensor 'GetSystemTimes / LibreHardwareMonitor' partial }
        $sensor.threshold_c = 65
        $status = if ($sensor.avg_temperature_c -ge $sensor.threshold_c) { 'warning' } else { 'pass' }
        New-HealthResult $status '已采集 CPU 空闲温度。' $sensor 'GetSystemTimes / LibreHardwareMonitor'
    } finally {
        if ($started -and !$process.HasExited) { $process.Kill() }
        $process.Dispose()
    }
}
