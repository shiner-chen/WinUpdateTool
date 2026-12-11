function Format-HealthReport($snapshot, $format) {
    if ($format -eq 'json') { return ($snapshot | ConvertTo-Json -Depth 24) }
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add('ADLINK 健康检查报告')
    $lines.Add("机型 $($snapshot.machine)   检查 $($snapshot.run_id)")
    $lines.Add("版本 $($snapshot.version)   开始 $($snapshot.started_at)   结束 $($snapshot.finished_at)")
    foreach ($item in $snapshot.items) {
        $label = @{ pass = '通过'; warning = '需关注'; error = '异常'; unknown = '无法判定'; not_applicable = '不适用' }[[string]$item.status]
        $lines.Add("[$label] $($item.name)  $($item.message)")
        $lines.Add("来源 $($item.source)  $($item.source_status)  $($item.collected_at)")
        if ($item.detail) { $lines.Add(($item.detail | ConvertTo-Json -Depth 18)) }
    }
    $text = $lines -join "`r`n"
    if ($format -eq 'txt') { return $text }
    $escaped = [Net.WebUtility]::HtmlEncode($text)
    "<!doctype html><html lang='zh-CN'><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'><title>ADLINK 健康检查报告</title><style>body{font:16px system-ui,sans-serif;color:#182032;background:#f4f6f8;margin:2rem}pre{white-space:pre-wrap;overflow-wrap:anywhere;background:#fff;padding:1.5rem;border:1px solid #dde3ec;line-height:1.5}</style><main><pre>$escaped</pre></main></html>"
}

function Get-HealthReportDirectory {
    if ($env:ADLINK_HEALTH_REPORT_DIR) { return [IO.Path]::GetFullPath($env:ADLINK_HEALTH_REPORT_DIR) }
    Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'ADLINK Maintenance Tool\Health Reports'
}

function Save-HealthReports($snapshot) {
    $directory = [IO.Directory]::CreateDirectory((Get-HealthReportDirectory)).FullName
    $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    foreach ($format in 'html','txt','json') {
        $path = Join-Path $directory ('Health-{0}-{1}.{2}' -f $timestamp,$snapshot.run_id,$format)
        [IO.File]::WriteAllText($path,(Format-HealthReport $snapshot $format),[Text.UTF8Encoding]::new($false))
    }
    $directory
}
