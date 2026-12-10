#Requires -Version 5.1
[CmdletBinding()]
param([Parameter(Mandatory=$true)][guid]$RunId,[ValidateSet('html','txt','json')][string]$Format='html',[string]$StateDirectory,[string]$OutputPath)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../common/json-output.ps1')
. (Join-Path $PSScriptRoot 'report.ps1')
if (!$StateDirectory) { $StateDirectory = Join-Path $env:LOCALAPPDATA 'ADLINK Maintenance Tool\Health' }
try {
    $snapshot = [IO.File]::ReadAllText((Join-Path $StateDirectory "$RunId.json"),[Text.Encoding]::UTF8) | ConvertFrom-Json
    $content = Format-HealthReport $snapshot $Format
    if ($OutputPath) { [IO.File]::WriteAllText([IO.Path]::GetFullPath($OutputPath),$content,[Text.UTF8Encoding]::new($false)) }
    Write-JsonOutput -Success $true -Message '报告已生成。' -Data @{ content = $content; name = "Adlink-Health-$RunId.$Format" }
} catch { Write-JsonError -ErrorCode 'HEALTH_REPORT_FAILED' -Message $_.Exception.Message; exit 1 }
