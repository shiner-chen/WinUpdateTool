#Requires -Version 5.1
param([long]$StartUnixMs, [long]$EndUnixMs)
. (Join-Path $PSScriptRoot '..\diagnostic\collector-common.ps1')
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$start = [DateTimeOffset]::FromUnixTimeMilliseconds($StartUnixMs).UtcDateTime
$end = [DateTimeOffset]::FromUnixTimeMilliseconds($EndUnixMs).UtcDateTime.AddMilliseconds(1)
$filters = @{ 'Microsoft-Windows-WHEA-Logger' = @(17,18,19,20,46,47); 'Display' = @(4101) }
$details = @()
$events = @()
try {
    $log = Get-WinEvent -ListLog System
    if (!$log.IsEnabled) { throw 'System event log is disabled.' }
    $oldest = if ($log.RecordCount -gt 0) { (Get-WinEvent -LogName System -Oldest -MaxEvents 1).TimeCreated.ToUniversalTime() }
    if (!$oldest -or $oldest -gt $start) { $details += @{ source = 'System'; status = 'partial_history' } }
    foreach ($filter in $filters.GetEnumerator()) {
        try {
            $records = @(Get-WinEvent -FilterHashtable @{
                LogName='System'; ProviderName=$filter.Key; ID=$filter.Value; StartTime=$start; EndTime=$end
            } -MaxEvents 129 -ErrorAction Stop)
            if ($records.Count -gt 128) { $details += @{source=$filter.Key; status='limited'} }
            $events += @(foreach ($record in $records | Select-Object -First 128) {
                @{
                    at = ([DateTimeOffset]$record.TimeCreated).ToString('O')
                    provider = $record.ProviderName
                    id = $record.Id
                    record_id = $record.RecordId
                    severity = if ($record.ProviderName -eq 'Display' -or $record.Id -in 18,20,46) {'error'} else {'warning'}
                }
            })
        } catch {
            if ($_.FullyQualifiedErrorId -notmatch '^NoMatchingEventsFound') { $details += Get-DiagnosticError $filter.Key $_ }
        }
    }
} catch { $details += Get-DiagnosticError 'System' $_ }
$status = if (@($details | Where-Object status -eq 'denied').Count) { 'denied' }
    elseif ($details.Count) { 'partial' } elseif ($events.Count) { 'read' } else { 'empty' }
@{ status=$status; events=$events; details=$details } | ConvertTo-Json -Depth 5 -Compress
