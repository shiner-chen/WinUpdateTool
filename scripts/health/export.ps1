#Requires -Version 5.1
[CmdletBinding(DefaultParameterSetName='Report')]
param(
    [Parameter(ParameterSetName='Report', Mandatory=$true)][guid]$RunId,
    [Parameter(ParameterSetName='Report')][ValidateSet('html','txt','json')][string]$Format = 'html',
    [Parameter(ParameterSetName='Report')][string]$StateDirectory,
    [Parameter(ParameterSetName='Report')][string]$OutputPath,
    [Parameter(ParameterSetName='Report')][switch]$Save,
    [Parameter(ParameterSetName='OpenDirectory', Mandatory=$true)][switch]$OpenDirectory
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../common/json-output.ps1')
. (Join-Path $PSScriptRoot 'report.ps1')
try {
    if ($OpenDirectory) {
        $directory = [IO.Directory]::CreateDirectory((Get-HealthReportDirectory)).FullName
        Start-Process -FilePath $directory -Verb Open
        Write-JsonOutput -Success $true -Message '报告目录已打开。' -Data @{ directory = $directory }
        return
    }
    if (!$StateDirectory) { $StateDirectory = Join-Path $env:LOCALAPPDATA 'ADLINK Maintenance Tool\Health' }
    $snapshot = [IO.File]::ReadAllText((Join-Path $StateDirectory "$RunId.json"), [Text.Encoding]::UTF8) | ConvertFrom-Json
    $content = Format-HealthReport $snapshot $Format
    $name = "Adlink-Health-$RunId.$Format"
    if ($Save) {
        $directory = [IO.Directory]::CreateDirectory((Get-HealthReportDirectory)).FullName
        $path = Join-Path $directory $name
        $temporary = "$path.$([guid]::NewGuid().ToString('N')).tmp"
        try {
            [IO.File]::WriteAllText($temporary, $content, [Text.UTF8Encoding]::new($false))
            Move-Item -LiteralPath $temporary -Destination $path -Force
        } finally {
            if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
        }
        Write-JsonOutput -Success $true -Message '报告已保存。' -Data @{ path = $path; name = $name }
        return
    }
    if ($OutputPath) { [IO.File]::WriteAllText([IO.Path]::GetFullPath($OutputPath), $content, [Text.UTF8Encoding]::new($false)) }
    Write-JsonOutput -Success $true -Message '报告已生成。' -Data @{ content = $content; name = $name }
} catch { Write-JsonError -ErrorCode 'HEALTH_REPORT_FAILED' -Message $_.Exception.Message; exit 1 }
