Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\common\json-output.ps1')

function Get-DiagnosticCoverage {
    param($Source, [long]$Start, [long]$End, $Oldest, [int]$Count, [bool]$Limited)
    $status = if ($Limited) { 'limited' } elseif ($null -eq $Oldest -or $Oldest -gt $Start) { 'partial_history' }
        elseif ($Count -eq 0) { 'empty' } else { 'read' }
    $result = @{ source = $Source; status = $status; requested_window = @{ start = $Start; end = $End } }
    if ($null -ne $Oldest -and $Oldest -lt $End) { $result.retained_window = @{ start = [Math]::Max($Oldest,$Start); end = $End } }
    $result
}

function Get-DiagnosticError {
    param($Source, $Record)
    $exception = $Record.Exception
    $status = if ($exception -is [UnauthorizedAccessException] -or $Record.CategoryInfo.Category -eq 'PermissionDenied') { 'denied' }
        elseif ($Record.CategoryInfo.Category -eq 'ObjectNotFound') { 'missing' } else { 'failed' }
    @{ source = $Source; status = $status; detail = $exception.Message }
}

function ConvertTo-DiagnosticTime {
    param([datetime]$Date)
    [DateTimeOffset]::new($Date).ToUnixTimeSeconds()
}

function ConvertFrom-SetupApiLog {
    param([System.Collections.Generic.IEnumerable[string]]$Lines)
    $record = $null
    foreach ($line in $Lines) {
        if ($line -match '^>>>\s+\[(.+)\s+-\s+(.+)\]') {
            $component = $Matches[2]
            $record = @{ kind = 'driver'; title = $Matches[1]; component_id = $component }
        } elseif ($null -ne $record) {
            if ($line -match 'Section start (\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2})') {
                $date = [datetime]::ParseExact($Matches[1], 'yyyy/MM/dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
                $record.time = ConvertTo-DiagnosticTime $date
            } elseif ($line -match 'Published Inf Path:\s+(.+\.inf)\s*$') {
                $record.inf = [IO.Path]::GetFileName($Matches[1])
            } elseif ($line -match '^\s*(?:dvi|inf):\s*(?:Driver\s+)?Version\s*[-=:]\s*(\d+(?:\.\d+)+)') {
                $record.version = $Matches[1]
            } elseif ($line -match '^<<<\s+\[Exit status:\s+(.+)\]') {
                if ($Matches[1] -eq 'SUCCESS' -and $record.ContainsKey('time') -and
                    ($record.ContainsKey('inf') -or $record.title -match 'Device Install|Driver Install')) { $record }
                $record = $null
            }
        }
    }
}
