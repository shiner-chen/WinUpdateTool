#Requires -Version 5.1

function Install-DriverInfFile {
    param([IO.FileInfo]$File)

    $tool = Join-Path $env:SystemRoot 'System32\pnputil.exe'
    $output = @(& $tool /add-driver $file.FullName /install | ForEach-Object {
        if ($_ -ne '') {
            Write-Log -LogFile $logFile -Level INFO -Message $_
            $_
        }
    })
    $code = $LASTEXITCODE
    $status = switch ($code) {
        0 { 'processed' }
        3010 { 'processed' }
        259 {
            if ($output -match '已成功添加驱动程序(?:程序)?包|Driver package added successfully|already in the driver store') {
                'processed'
            } else { 'failed' }
        }
        default { 'failed' }
    }
    if ($status -eq 'failed') {
        Write-Log -LogFile $logFile -Level WARN -Message "$($file.Name) 未完成（PnPUtil 退出码 $code）。"
    }
    @{ path = $file.FullName; status = $status; exit_code = $code }
}

function Test-SerialIoDeviceMatch {
    param([IO.FileInfo[]]$Infs)

    # The Intel ADL-PCH bundle has four base INFs with a single x64 model section each.
    if ($Infs.Count -ne 4 -or @($Infs | Where-Object Name -notmatch '^ialpss2_(gpio2|i2c|spi|uart2)_adl\.inf$').Count) {
        return $null
    }
    $hardwareIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($inf in $Infs) {
        $contents = Get-Content -LiteralPath $inf.FullName -Raw
        $models = [regex]::Match($contents, '(?ims)^\[Intel\.NTamd64\.10\.0\][ \t]*\r?\n(.*?)(?=^\s*\[|\z)')
        if (-not $models.Success) { return $null }
        $entries = @($models.Groups[1].Value -split '\r?\n' | Where-Object { $_ -notmatch '^\s*(;.*)?$' })
        if (-not $entries.Count) { return $null }
        foreach ($entry in $entries) {
            $model = [regex]::Match($entry, '(?i)^[^=]+=[^,]+,\s*((?:PCI|ACPI)\\[A-Z0-9_&]+)\s*(?:;.*)?$')
            if (-not $model.Success) { return $null }
            [void]$hardwareIds.Add($model.Groups[1].Value)
        }
    }

    $tool = Join-Path $env:SystemRoot 'System32\pnputil.exe'
    $output = & $tool /enum-devices /connected /deviceids
    if ($LASTEXITCODE -ne 0) { return $null }
    # Match ASCII IDs independently of translated PnPUtil field labels.
    $presentIds = [regex]::Matches(($output -join [Environment]::NewLine), '(?im)(?:^|:)[ \t]*((?:PCI|ACPI)\\[A-Z0-9_&]+)[ \t]*\r?$')
    if (-not $presentIds.Count) { return $null }
    foreach ($presentId in $presentIds) {
        if ($hardwareIds.Contains($presentId.Groups[1].Value)) { return $true }
    }
    return $false
}

function Invoke-DriverSetup {
    param([IO.FileInfo]$File, [string]$WorkDirectory)

    $workingDirectory = $File.DirectoryName
    $installer = $File.FullName
    $responseFile = Join-Path $workingDirectory 'setup.iss'
    $realtekLog = $null
    $serialIoReport = $null
    if ($File.Extension -eq '.msi') {
        $installer = Join-Path $env:SystemRoot 'System32\msiexec.exe'
        $arguments = '/i "{0}" /quiet /norestart REBOOT=ReallySuppress' -f $File.FullName
    } elseif ($File.Name -eq 'Setup.exe' -and (Test-Path -LiteralPath $responseFile -PathType Leaf) -and
              (Select-String -LiteralPath $responseFile -Pattern '^Company\s*=\s*Realtek\b' -Quiet)) {
        $realtekLog = Join-Path $WorkDirectory 'realtek-install.log'
        $arguments = '/s /norestart /f1"{0}" /f2"{1}"' -f $responseFile, $realtekLog
    } elseif ($File.Name -eq 'SetupSerialIO.exe') {
        $serialIoReport = Join-Path (Split-Path -Parent $logFile) ('serialio-' + [guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($serialIoReport)
        $arguments = '-s -report "{0}"' -f $serialIoReport
    } elseif ($File.Name -eq 'SetupME.exe') {
        $arguments = '-s -report "{0}"' -f $WorkDirectory
    } elseif ($File.Name -match '^(SetupChipset|MEISetup|igxpin)\.exe$' -or $File.VersionInfo.CompanyName -match '^Intel\b') {
        $arguments = '-s -norestart'
    } else {
        $arguments = '/s /norestart'
    }

    Write-Log -LogFile $logFile -Level INFO -Message "正在运行安装程序 $($File.Name)。"
    $process = Start-Process -FilePath $installer -ArgumentList $arguments -WorkingDirectory $workingDirectory -WindowStyle Hidden -Wait -PassThru
    $exitCode = $process.ExitCode
    if ($exitCode -eq 1641) {
        $shutdown = Join-Path $env:SystemRoot 'System32\shutdown.exe'
        try {
            $abort = Start-Process -FilePath $shutdown -ArgumentList '/a' -WindowStyle Hidden -Wait -PassThru
            $message = if ($abort.ExitCode -eq 0) { '已取消安装程序请求的自动重启。' } else { '安装程序发起了重启，Windows 未确认取消。' }
        } catch {
            $message = "安装程序发起了重启，Windows 未确认取消。$($_.Exception.Message)"
        }
        Write-Log -LogFile $logFile -Level WARN -Message $message
    }
    if ($exitCode -notin 0, 1641, 3010) {
        $message = "安装程序退出码 $exitCode。"
        if ($serialIoReport -and (Get-ChildItem -LiteralPath $serialIoReport -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1)) {
            $message += " Intel 安装报告位于 $serialIoReport。"
        }
        return @{ status = 'failed'; exit_code = $exitCode; reboot_required = $false; message = $message }
    }
    if ($realtekLog) {
        $result = if (Test-Path -LiteralPath $realtekLog -PathType Leaf) {
            Select-String -LiteralPath $realtekLog -Pattern '^\s*ResultCode\s*=\s*(-?\d+)\s*$' | Select-Object -First 1
        }
        if (-not $result -or $result.Matches[0].Groups[1].Value -ne '0') {
            $detail = if ($result) { $result.Line.Trim() } else { '缺少 ResultCode' }
            return @{ status = 'failed'; exit_code = $exitCode; reboot_required = ($exitCode -ne 0); message = "Realtek 静默安装未完成（$detail）。" }
        }
    }
    return @{ status = 'processed'; exit_code = $exitCode; reboot_required = ($exitCode -ne 0) }
}

function Install-OfflineDriverPackage {
    param([IO.FileInfo]$Package)

    $temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
    $name = 'adlink-driver-' + [guid]::NewGuid().ToString('N')
    $workspace = Join-Path $temporaryRoot $name
    [void][IO.Directory]::CreateDirectory($workspace)
    try {
        if ($Package.Extension -ne '.zip') {
            return (Invoke-DriverSetup -File $Package -WorkDirectory $workspace)
        }

        $extracted = Join-Path $workspace 'package'
        Write-Log -LogFile $logFile -Level INFO -Message "正在解压 $($Package.Name)。"
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory($Package.FullName, $extracted)
        $files = @(Get-ChildItem -LiteralPath $extracted -File -Recurse)
        $installer = $files | Where-Object {
            $_.Extension -eq '.exe' -and $_.BaseName -match '^(setup|install|setupchipset|setupserialio|meisetup|setupme|igxpin)([-_ ]?(x64|64|amd64))?$'
        } | Sort-Object { $_.FullName.Length }, FullName | Select-Object -First 1
        if (-not $installer) {
            $installer = $files | Where-Object Extension -eq '.msi' |
                Sort-Object { $_.FullName.Length }, FullName | Select-Object -First 1
        }
        $infs = @($files | Where-Object Extension -eq '.inf' | Sort-Object FullName)
        if ($installer) {
            if ($installer.Name -eq 'SetupSerialIO.exe' -and ($false -eq (Test-SerialIoDeviceMatch -Infs $infs))) {
                return @{
                    status = 'failed'
                    not_applicable = $true
                    reboot_required = $false
                    message = '本机当前未枚举到此 Intel Serial IO 驱动包支持的控制器，已跳过安装。'
                }
            }
            return (Invoke-DriverSetup -File $installer -WorkDirectory $workspace)
        }

        if (-not $infs.Count) { throw '压缩包内没有可识别的安装程序或 INF。' }
        $drivers = @(foreach ($inf in $infs) { Install-DriverInfFile -File $inf })
        $failed = @($drivers | Where-Object { $_.status -eq 'failed' }).Count
        $reboot = @($drivers | Where-Object { $_.exit_code -eq 3010 }).Count -gt 0
        if ($failed -gt 0) {
            return @{ status = 'failed'; reboot_required = $reboot; message = "$failed 个 INF 处理失败。" }
        }
        return @{ status = 'processed'; reboot_required = $reboot }
    } finally {
        try {
            $resolved = Get-Item -LiteralPath $workspace -Force
            if ($resolved.FullName -ne $workspace -or $resolved.Parent.FullName.TrimEnd('\') -ne $temporaryRoot -or
                $resolved.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
                throw '无法确认临时解压目录。'
            }
            # Directory.Delete removes any directory links themselves without following them.
            [IO.Directory]::Delete($resolved.FullName, $true)
        } catch {
            Write-Log -LogFile $logFile -Level WARN -Message "无法清理临时目录 $workspace。$($_.Exception.Message)"
        }
    }
}

function Install-OfflineDriverPackages {
    param([IO.DirectoryInfo]$Root)

    $packages = @(Get-ChildItem -LiteralPath $Root.FullName -File |
        Where-Object {
            $_.Extension -in '.zip', '.msi', '.exe' -and
            -not $_.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)
        } | Sort-Object Name)
    if (-not $packages.Count) {
        Write-JsonError -ErrorCode 'DRIVER_SOURCE_EMPTY' -Message '目录中没有可安装的 ZIP、MSI 或 EXE 驱动包。'
        exit 1
    }

    $index = 0
    $results = @(
        foreach ($package in $packages) {
            $index++
            Write-Log -LogFile $logFile -Level INFO -Message "正在处理 $index/$($packages.Count)。$($package.Name)"
            try {
                $result = Install-OfflineDriverPackage -Package $package
            } catch {
                $result = @{ status = 'failed'; reboot_required = $false; message = $_.Exception.Message }
            }
            $result.path = $package.FullName
            if ($result.status -eq 'failed') {
                Write-Log -LogFile $logFile -Level WARN -Message "$($package.Name) 安装未完成。$($result.message)"
            } else {
                Write-Log -LogFile $logFile -Level OK -Message "$($package.Name) 已处理。"
            }
            $result
        }
    )
    $failed = @($results | Where-Object { $_.status -eq 'failed' }).Count
    $reboot = @($results | Where-Object { $_.reboot_required }).Count -gt 0
    $data = @{ packages = $results; reboot_required = $reboot }
    $message = "已处理 $($results.Count - $failed) 个驱动包，$failed 个未完成。"
    if ($failed -gt 0) {
        if ($results.Count -eq 1) { $message += $results[0].message }
        $inapplicable = @($results | Where-Object { $_['not_applicable'] -eq $true }).Count
        $code = if ($inapplicable -eq $results.Count) { 'DRIVER_SOURCE_EMPTY' } else { 'DRIVER_INSTALL_INCOMPLETE' }
        Write-JsonError -ErrorCode $code -Message $message -Data $data
        exit 1
    }
    Write-JsonOutput -Success $true -Message $message -Data $data
}

