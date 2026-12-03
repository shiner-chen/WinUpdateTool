#Requires -Version 5.1
param([long]$StartUtc,[long]$EndUtc,[int]$MaxPerChannel=2000,[ValidateSet('System','Application')][string]$Channel,[ValidateSet(7,30,90)][int]$Days=7)
. (Join-Path $PSScriptRoot 'collector-common.ps1')
$start = [DateTimeOffset]::FromUnixTimeSeconds($StartUtc).UtcDateTime
$end = [DateTimeOffset]::FromUnixTimeSeconds($EndUtc).UtcDateTime
$extended = $start.AddDays(-1)
$localStart = $start.ToLocalTime().Date
$step = if ($Days -eq 7) { 1 } else { 7 }
if ($step -eq 7) { $localStart = $localStart.AddDays(-(([int]$localStart.DayOfWeek + 6) % 7)) }
$boundaries = @(for ($date = $localStart; $date.ToUniversalTime() -lt $end; $date=$date.AddDays($step)) {
    @{ start=[Math]::Max($StartUtc,(ConvertTo-DiagnosticTime $date)); end=[Math]::Min($EndUtc,(ConvertTo-DiagnosticTime $date.AddDays($step))) }
})
$filters = if ($Channel -eq 'System') {
    @{
        'Microsoft-Windows-Kernel-General' = @(12)
        'Microsoft-Windows-Kernel-Power' = @(41)
        'EventLog' = @(6008)
        'Microsoft-Windows-WER-SystemErrorReporting' = @(1001)
        'BugCheck' = @(1001)
        'Display' = @(4101)
        'Microsoft-Windows-WHEA-Logger' = @(17,18,19,20,46,47)
        'Microsoft-Windows-Kernel-PnP' = @(219)
    }
} else {
    @{ 'Application Error' = @(1000); 'Application Hang' = @(1002); 'Windows Error Reporting' = @(1001) }
}
function Get-MatchingEvents {
    param([string]$Provider,[int[]]$Ids)
    try {
        Get-WinEvent -FilterHashtable @{LogName=$Channel;ProviderName=$Provider;ID=$Ids;StartTime=$extended;EndTime=$end} -MaxEvents ($MaxPerChannel+1) -ErrorAction Stop
    } catch {
        if ($_.FullyQualifiedErrorId -notmatch '^NoMatchingEventsFound|^NoMatchingProvidersFound|^LogsAndProvidersDontOverlap') { throw }
    }
}

try {
    $log = Get-WinEvent -ListLog $Channel
    $oldest = if ($log.RecordCount -gt 0) {
        ConvertTo-DiagnosticTime ((Get-WinEvent -LogName $Channel -Oldest -MaxEvents 1).TimeCreated)
    }
    $collectionErrors = @()
    $matching = @(foreach ($filter in $filters.GetEnumerator()) {
        try { Get-MatchingEvents $filter.Key $filter.Value }
        catch { $collectionErrors += Get-DiagnosticError "$Channel/$($filter.Key)" $_ }
    })
    $anchors = @($matching | Where-Object ProviderName -eq 'Microsoft-Windows-Kernel-General' | Sort-Object TimeCreated, RecordId)
    $matchesInRange = @($matching | Where-Object ProviderName -ne 'Microsoft-Windows-Kernel-General' |
        Sort-Object -Property TimeCreated,RecordId -Descending)
    $events = @(foreach ($event in ($matchesInRange | Select-Object -First $MaxPerChannel)) {
        $time = ConvertTo-DiagnosticTime $event.TimeCreated
        if ($time -ge $EndUtc) { continue }
        $named = @{}
        $xml = [xml]$event.ToXml()
        $fields = @{}
        foreach ($value in $xml.SelectNodes("//*[local-name()='EventData']/*[local-name()='Data']")) {
            $key = $value.GetAttribute('Name')
            if ($key) { $named[$key] = $value.InnerText }
        }
        foreach ($key in $named.Keys) { $fields[$key] = $named[$key] }
        $report = @($named['ReportId'],$named['IntegratorReportId'] | Where-Object { $_ -and $_ -notmatch '^(\{?0{8}-0{4}-0{4}-0{4}-0{12}\}?|0)$' } | Select-Object -First 1)
        if ($named['EventName']) { $fields.event_name = $named['EventName'] }
        if ($named['AppName']) { $fields.app = $named['AppName'] }
        if ($named['EventName'] -eq 'LiveKernelEvent' -and $named['P1']) { $fields.code = $named['P1'] }
        if ($named['EventName'] -and $named['EventName'] -ne 'LiveKernelEvent' -and $named['P1']) { $fields.app = $named['P1'] }
        if ($named['FailureName']) { $fields.component_id = $named['FailureName'] }
        if ($named['DeviceInstanceId']) { $fields.component_id = $named['DeviceInstanceId'] }
        if ($named['BugcheckCode'] -match '^\d+$') { $fields.code = '0x{0:x}' -f [uint32]$named['BugcheckCode'] }
        if ($Channel -eq 'System' -and $event.Id -eq 1001 -and $named['param1'] -match '^(0x[0-9a-fA-F]+)') { $fields.code = $Matches[1] }
        $occurred = $null
        $boot = $null
        if ($Channel -eq 'System' -and $event.Id -in 41,6008,1001) {
            $anchor = $anchors | Where-Object { $_.TimeCreated -le $event.TimeCreated } | Select-Object -Last 1
            if ($anchor -and ($event.TimeCreated-$anchor.TimeCreated).TotalMinutes -le 15) { $boot = [string]$anchor.RecordId }
            if ($event.Id -eq 6008 -and $event.Properties.Count -ge 2) {
                $date = [datetime]::MinValue
                $value = ("$($event.Properties[1].Value) $($event.Properties[0].Value)" -replace '[\u200e\u200f\u202a-\u202e]','')
                if ([datetime]::TryParse($value,[ref]$date) -and $date -lt $event.TimeCreated) {
                    $occurred = ConvertTo-DiagnosticTime $date
                }
            }
        }
        $message = try { $event.FormatDescription() } catch { $null }
        if ($message -and $message.Length -gt 8192) { $message = $message.Substring(0,8192) }
        @{
            channel=$Channel; provider=$event.ProviderName; event_id=$event.Id; record_id=$event.RecordId
            recorded_at=$time; occurred_at=$occurred; boot_key=$boot; report_id=if($report.Count){([string]$report[0]).Trim('{}').ToLowerInvariant()};
            fields=$fields; message=$message
        }
    })
    $coverage = Get-DiagnosticCoverage -Source $Channel -Start $StartUtc -End $EndUtc -Oldest $oldest -Count $events.Count -Limited ($matchesInRange.Count -gt $MaxPerChannel)
    Write-JsonOutput -Success $true -Message '事件日志已读取。' -Data @{ events=$events; bucket_boundaries=$boundaries; sources=@($coverage)+$collectionErrors }
} catch {
    Write-JsonOutput -Success $true -Message '事件日志无法读取。' -Data @{events=@();sources=@((Get-DiagnosticError $Channel $_))}
}
