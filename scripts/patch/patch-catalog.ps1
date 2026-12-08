#Requires -Version 5.1

function Find-PatchCatalogEntry {
    param($Entries, [string]$Id, [string]$Kb, [string]$Build, [string]$Architecture)

    $exact = @($Entries | Where-Object id -eq $Id)
    if ($exact.Count -eq 1) { return $exact[0] }
    if ($Build -and $Architecture) {
        $target = [regex]::Escape($Build)
        $arch = [regex]::Escape($Architecture)
        $identifier = [regex]::Escape($Kb)
        $matchesForTarget = @($Entries | Where-Object {
            $_.title -match "\b$arch-based Systems\b" -and
            $_.title -match "\($identifier\)" -and $_.title -match "\($target\)\s*$"
        })
        if ($matchesForTarget.Count -eq 1) { return $matchesForTarget[0] }
    }
    throw '微软更新目录中没有唯一匹配的独立安装包。'
}

function Get-PatchCatalogFiles {
    param([string]$Html)

    $pattern = "(?im)^\s*downloadInformation\[0\]\.files\[(?<index>\d+)\]\.(?<key>url|sha256)\s*=\s*'(?<value>[^']*)';"
    $entries = @{}
    foreach ($match in [regex]::Matches($Html, $pattern)) {
        $index = [int]$match.Groups['index'].Value
        if (!$entries.ContainsKey($index)) { $entries[$index] = @{} }
        $entries[$index][$match.Groups['key'].Value.ToLowerInvariant()] = $match.Groups['value'].Value
    }
    if (!$entries.Count) { throw '微软更新目录未返回独立安装文件。' }
    $names = @{}
    foreach ($index in ($entries.Keys | Sort-Object)) {
        $item = $entries[$index]
        $uri = $null
        if (![uri]::TryCreate([string]$item['url'], [UriKind]::Absolute, [ref]$uri) -or
            $uri.Scheme -ne 'https' -or !$uri.IsDefaultPort -or $uri.UserInfo -or
            $uri.Host -notmatch '^(?:download\.windowsupdate\.com|[a-z0-9.-]+\.download\.windowsupdate\.com|catalog\.sf\.dl\.delivery\.mp\.microsoft\.com)$') {
            throw '微软更新目录返回了不受支持的下载地址。'
        }
        $name = $uri.Segments[-1]
        if ($name -notmatch '^[a-z0-9][a-z0-9._-]*\.(msu|cab)$' -or $names.ContainsKey($name)) {
            throw '微软更新目录返回了不受支持或重复的安装文件名。'
        }
        $names[$name] = $true
        $hash = [Convert]::FromBase64String([string]$item['sha256'])
        if ($hash.Length -ne 32) { throw '独立安装包缺少有效的 SHA-256 校验值。' }
        @{ uri = $uri; name = $name; sha256 = [BitConverter]::ToString($hash).Replace('-','') }
    }
}

function Save-PatchCatalogFile {
    param($Package, [string]$Directory, [IO.DriveInfo]$Drive)

    $destination = Join-Path $Directory $Package.name
    $request = [Net.HttpWebRequest]::Create($Package.uri)
    $request.AllowAutoRedirect = $false
    $request.Timeout = 30000
    $request.ReadWriteTimeout = 30000
    $response = $request.GetResponse()
    try {
        if ([int]$response.StatusCode -ne 200) { throw "补丁下载返回 HTTP $([int]$response.StatusCode)。" }
        $total = $response.ContentLength
        if ($total -gt $Drive.AvailableFreeSpace) { throw '保存补丁的磁盘空间不足。' }
        Write-Host "补丁下载进度 开始"
        $stream = $response.GetResponseStream()
        try {
            $output = [IO.File]::Open($destination, [IO.FileMode]::CreateNew)
            try {
                $buffer = New-Object byte[] 1048576
                $downloaded = 0L
                $lastPercent = -1
                while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    $output.Write($buffer, 0, $read)
                    $downloaded += $read
                    if ($total -gt 0) {
                        $percent = [Math]::Min(99, [Math]::Floor(100.0 * $downloaded / $total))
                        if ($percent -ne $lastPercent) {
                            Write-Host "补丁下载进度 $percent%"
                            $lastPercent = $percent
                        }
                    }
                }
                if ($total -ge 0 -and $downloaded -ne $total) { throw '补丁下载不完整。' }
            } finally { $output.Dispose() }
        } finally { $stream.Dispose() }
        if ((Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash -ne $Package.sha256) {
            throw '补丁文件的 SHA-256 校验失败。'
        }
        Write-Host '补丁下载进度 100%'
    } finally {
        $response.Dispose()
        Write-Host '补丁下载进度 结束'
    }
}
