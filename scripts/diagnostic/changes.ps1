#Requires -Version 5.1
param([long]$StartUtc,[long]$EndUtc,[int]$MaxPerSource=1000,[ValidateSet('update','driver')][string]$Kind)
. (Join-Path $PSScriptRoot 'collector-common.ps1')
try {
    $limited = $false
    $records = if ($Kind -eq 'update') {
        $session = New-Object -ComObject Microsoft.Update.Session
        $searcher = $session.CreateUpdateSearcher()
        $total = $searcher.GetTotalHistoryCount()
        $pageSize = 100
        $maxEntries = 10000
        :history for ($index = 0; $index -lt $total -and $index -lt $maxEntries; $index += $pageSize) {
            foreach ($row in $searcher.QueryHistory($index,[Math]::Min($pageSize,$total-$index))) {
                $time = ConvertTo-DiagnosticTime $row.Date
                if ($time -lt $StartUtc) { $maxEntries = $total; break history }
                if ($row.Operation -eq 1 -and $row.ResultCode -eq 2 -and $time -lt $EndUtc) {
                    $kb = if ($row.Title -match '\bKB\d+\b') { $Matches[0] }
                    @{ kind='update'; time=$time; title=$row.Title; kb=$kb }
                }
            }
        }
        $limited = $total -gt $maxEntries
    } else {
        ConvertFrom-SetupApiLog ([IO.File]::ReadLines((Join-Path $env:SystemRoot 'INF\setupapi.dev.log'))) |
            Where-Object { $_.time -ge $StartUtc -and $_.time -lt $EndUtc } | Sort-Object { $_.time } -Descending
    }
    $records = @($records | Where-Object { $_ })
    $limited = $limited -or $records.Count -gt $MaxPerSource
    $status = if ($limited) { 'limited' } elseif ($records.Count) { 'read' } else { 'empty' }
    Write-JsonOutput -Success $true -Message '变更记录已读取。' -Data @{
        changes=@($records | Select-Object -First $MaxPerSource)
        sources=@(@{ source=$Kind; status=$status; requested_window=@{start=$StartUtc;end=$EndUtc} })
    }
} catch {
    Write-JsonOutput -Success $true -Message '变更记录无法读取。' -Data @{ changes=@(); sources=@((Get-DiagnosticError $Kind $_)) }
}
