#Requires -Version 5.1
param(
    [Parameter(Mandatory=$true)][string]$Directory,
    [Parameter(Mandatory=$true)][string]$UpdateIds,
    [switch]$Install
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\common\json-output.ps1')
. (Join-Path $PSScriptRoot '..\common\logger.ps1')
. (Join-Path $PSScriptRoot '..\common\admin-check.ps1')
. (Join-Path $PSScriptRoot 'patch-identity.ps1')
. (Join-Path $PSScriptRoot 'patch-catalog.ps1')
$logFile = Get-MaintenanceLogPath 'catalog-patch.log'
$catalog = 'https://www.catalog.update.microsoft.com'
try {
    if ($Install) { Assert-Admin | Out-Null }
    if ($Directory -notmatch '^[a-zA-Z]:[\\/]') { throw '请输入 Windows 本地补丁目录的绝对路径。' }
    $root = [IO.DirectoryInfo]::new([IO.Path]::GetFullPath($Directory))
    $drive = [IO.DriveInfo]::new($root.Root.FullName)
    if ($drive.DriveType -notin 'Fixed','Removable') { throw '请选择本地磁盘上的补丁目录。' }
    for ($parent = $root; $null -ne $parent; $parent = $parent.Parent) {
        if ($parent.Exists -and $parent.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
            throw '请选择不经过符号链接的补丁目录。'
        }
    }
    $root.Create()
    $ids = @($UpdateIds.Split(',') | ForEach-Object { ([guid]$_).ToString() } | Select-Object -Unique)
    $machine = Get-ItemPropertyValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -Name PROCESSOR_ARCHITECTURE
    $architecture = if ($machine -eq 'AMD64') { 'x64' } else { $machine.ToLowerInvariant() }
    $session = New-Object -ComObject Microsoft.Update.Session
    $search = $session.CreateUpdateSearcher().Search("IsInstalled=0 and IsHidden=0 and Type='Software'")
    if ($search.ResultCode -ne 2) { throw "Windows Update 查询未完成（结果 $($search.ResultCode)）。" }
    $updates = @{}
    foreach ($update in $search.Updates) { $updates[[string]$update.Identity.UpdateID] = $update }

    $entriesByKb = @{}
    $reboot = $false
    $results = @(foreach ($id in $ids) {
        $entry = @{ title = $id; status = 'download_failed' }
        $stage = $null
        try {
            if (!$updates.ContainsKey($id)) { throw '此更新已不在本机可用更新列表中。' }
            $update = $updates[$id]
            $entry.title = [string]$update.Title
            $kb = @($update.KBArticleIDs | Where-Object { $_ -match '^\d{5,10}$' } | Select-Object -First 1)
            if (!$kb.Count) { throw '该更新没有可用于查询独立安装包的 KB 编号。' }
            $kb = 'KB' + $kb[0]
            $build = [regex]::Match($entry.title,'\((\d{5}\.\d+)\)\s*$').Groups[1].Value
            if (!$entriesByKb.ContainsKey($kb)) {
                $page = Invoke-WebRequest -UseBasicParsing -Uri "$catalog/Search.aspx?q=$kb" -Headers @{ 'Accept-Language' = 'en-US' } -TimeoutSec 30
                $pattern = '(?is)<a\b[^>]*\bid=[''"](?<id>[a-f0-9-]{36})_link[''"][^>]*>\s*(?<title>[^<]+)</a>'
                $entriesByKb[$kb] = @(foreach ($match in [regex]::Matches($page.Content,$pattern)) {
                    @{ id = ([guid]$match.Groups['id'].Value).ToString(); title = [Net.WebUtility]::HtmlDecode($match.Groups['title'].Value.Trim()) }
                })
            }
            $catalogEntry = Find-PatchCatalogEntry $entriesByKb[$kb] $id $kb $build $architecture
            $catalogId = $catalogEntry.id
            $form = @{ updateIDs = ('[{{"size":0,"updateID":"{0}","uidInfo":"{0}"}}]' -f $catalogId) }
            $dialog = Invoke-WebRequest -UseBasicParsing -Uri "$catalog/DownloadDialog.aspx" -Method Post -Body $form -TimeoutSec 30
            $packages = @(Get-PatchCatalogFiles $dialog.Content)
            $destination = Join-Path $root.FullName ("$kb-$catalogId")
            if (Test-Path -LiteralPath $destination) {
                $existing = Get-Item -LiteralPath $destination -Force
                if ($existing -isnot [IO.DirectoryInfo] -or $existing.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
                    throw '已有同名路径，请选择其他补丁目录。'
                }
                $saved = @(Get-ChildItem -LiteralPath $destination -Force)
                if ($saved.Count -ne $packages.Count) { throw '已有同名目录的文件不完整，请选择其他补丁目录。' }
                foreach ($package in $packages) {
                    $file = Get-Item -LiteralPath (Join-Path $destination $package.name) -Force
                    if ($file -isnot [IO.FileInfo] -or $file.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint) -or
                        (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash -ne $package.sha256) {
                        throw '已有补丁文件未通过校验，请选择其他补丁目录。'
                    }
                }
            } else {
                $stage = $root.CreateSubdirectory(('.adlink-patch-' + [guid]::NewGuid().ToString('N')))
                foreach ($package in $packages) {
                    Write-Log -LogFile $logFile -Level INFO -Message "正在下载 $($package.name)"
                    Save-PatchCatalogFile $package $stage.FullName $drive
                }
                $stage.MoveTo($destination)
                $stage = $null
            }
            $entry.status = 'downloaded'
            $entry.path = $destination
            Write-Log -LogFile $logFile -Level OK -Message "独立安装包已保存到 $destination"
            if ($Install) {
                $entry.status = 'failed'
                Write-Log -LogFile $logFile -Level INFO -Message "正在安装 $($entry.title)"
                $output = & (Join-Path $PSScriptRoot 'offline-patch.ps1') -Directory $destination
                $result = $output | Select-Object -Last 1 | ConvertFrom-Json
                $entry.message = $result.message
                $details = $result.PSObject.Properties['data']
                if ($details -and $details.Value) {
                    $data = $details.Value
                    $reboot = $reboot -or [bool]$data.reboot_required
                    $entry.packages = @($data.patches)
                    if ($result.success -and $entry.packages.Count) {
                        $entry.status = if (@($entry.packages | Where-Object status -eq 'pending_reboot').Count) { 'pending_reboot' }
                            elseif (@($entry.packages | Where-Object status -eq 'installed').Count) { 'installed' }
                            elseif (@($entry.packages | Where-Object status -eq 'already_installed').Count) { 'already_installed' }
                            else { 'not_applicable' }
                    }
                }
            }
        } catch {
            $entry.message = $_.Exception.Message
            Write-Log -LogFile $logFile -Level WARN -Message "$($entry.title)。$($entry.message)"
        } finally {
            if ($stage -and $stage.Parent.FullName -eq $root.FullName -and $stage.Name -match '^\.adlink-patch-[0-9a-f]{32}$') {
                try { $stage.Delete($true) } catch { Write-Log -LogFile $logFile -Level WARN -Message "无法清理临时下载目录 $($stage.FullName)" }
            }
        }
        $entry
    })
    $action = if ($Install) { '下载安装' } else { '下载' }
    $finished = @($results | Where-Object status -in 'downloaded','installed','already_installed','not_applicable','pending_reboot').Count
    $data = @{patches=$results; reboot_required=$reboot}
    if ($finished -eq $ids.Count) {
        Write-JsonOutput -Success $true -Message "$action 完成，共 $finished 项。" -Data $data
    } else {
        Write-JsonError -ErrorCode 'PATCH_CATALOG_INCOMPLETE' -Message "已完成 $finished/$($ids.Count) 项$action，请查看处理结果。" -Data $data
        exit 1
    }
} catch { Write-PatchError $_ $logFile; exit 1 }
