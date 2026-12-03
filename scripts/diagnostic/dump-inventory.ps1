#Requires -Version 5.1
. (Join-Path $PSScriptRoot 'collector-common.ps1')
try {
    $settings = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\CrashControl'
    $configs = @{ 0='none'; 1='complete'; 2='kernel'; 3='small'; 7='automatic'; 10='active' }
    $code = [int]$settings.CrashDumpEnabled
    $config = if ($configs.ContainsKey($code)) { $configs[$code] } else { 'unknown' }
    $files = @()
    $sources = @(foreach ($kind in 'small','memory') {
        try {
            $key = if ($kind -eq 'small') { 'MinidumpDir' } else { 'DumpFile' }
            $configured = $settings.PSObject.Properties[$key]
            $fallback = if ($kind -eq 'small') { Join-Path $env:SystemRoot 'Minidump' } else { Join-Path $env:SystemRoot 'MEMORY.DMP' }
            $path = if ($configured -and $configured.Value) { [Environment]::ExpandEnvironmentVariables($configured.Value) } else { $fallback }
            $entries = if ($kind -eq 'small') {
                Get-ChildItem -LiteralPath $path -File -Filter '*.dmp'
            } else { Get-Item -LiteralPath $path }
            foreach ($file in $entries) {
                if ($file -is [IO.FileInfo] -and -not ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    $files += @{ kind = $kind; path = $file.FullName; name = $file.Name; size_bytes = $file.Length; modified_at = ConvertTo-DiagnosticTime $file.LastWriteTimeUtc }
                }
            }
            @{ source = $kind; status = if ($entries) { 'read' } else { 'empty' } }
        } catch { Get-DiagnosticError $kind $_ }
    })
    Write-JsonOutput -Success $true -Message '转储配置已读取。' -Data @{ current_type = $config; dumps = $files; sources = $sources }
} catch {
    Write-JsonError -Message $_.Exception.Message -ErrorCode 'DUMP_QUERY_FAILED'
    exit 1
}
