#Requires -Version 5.1
param(
    [Parameter(Mandatory=$true)][string]$Model,
    [Parameter(Mandatory=$true)][ValidateSet('Windows 10', 'Windows 11', 'Windows 10\11', 'All')][string]$Category,
    [Parameter(Mandatory=$true)][int]$PackageId,
    [string]$Destination = (Join-Path $env:LOCALAPPDATA 'ADLINK Maintenance Tool\Drivers'),
    [switch]$Install
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$ProgressPreference = 'SilentlyContinue'
. (Join-Path $PSScriptRoot '..\common\json-output.ps1')
. (Join-Path $PSScriptRoot '..\common\admin-check.ps1')

function Connect-AdlinkAccount {
    param([uri]$Origin, [int]$ProductId, $Session, [string]$Email, [string]$Password)

    $catalog = [uri]::new($Origin, "/Products/DownloadSoftwareDriver.aspx?lang=zh_cn&pdNo=$ProductId&kind=DR")
    $loginPath = '/Member/SignInDriver.aspx'
    $loginPage = [uri]::new($Origin, "$($loginPath)?lang=zh_cn&referURL=$([uri]::EscapeDataString($catalog.AbsoluteUri))")
    $html = (Invoke-WebRequest -Uri $loginPage -WebSession $Session -UseBasicParsing -TimeoutSec 60).Content
    $form = [regex]::Match($html, '(?is)<form\b(?<attributes>[^>]*\bid\s*=\s*["'']form1["''][^>]*)>(?<inputs>.*?)</form>')
    $action = [regex]::Match($form.Groups['attributes'].Value, '(?i)\baction\s*=\s*["'']([^"'']+)["'']')
    if (-not $action.Success) { throw '无法识别 ADLINK 登录表单，请使用浏览器登录。' }
    $submitUrl = [uri]::new($loginPage, [Net.WebUtility]::HtmlDecode($action.Groups[1].Value))
    if ($submitUrl.Scheme -ne 'https' -or $submitUrl.Authority -ne $Origin.Authority -or $submitUrl.AbsolutePath -ne $loginPath) {
        throw 'ADLINK 登录表单地址已变更，请使用浏览器登录。'
    }

    $userField = 'ctl00$CPContens$loginBox$emailBoxId'
    $passwordField = 'ctl00$CPContens$loginBox$passwordBoxId'
    $submitField = 'ctl00$CPContens$loginBox$loginBtn'
    $body = @{}
    $fields = @{}
    foreach ($inputTag in [regex]::Matches($form.Groups['inputs'].Value, '(?is)<input\b[^>]*>')) {
        $attribute = @{}
        foreach ($match in [regex]::Matches($inputTag.Value, '(?i)\b(name|type|value)\s*=\s*(?:"([^"]*)"|''([^'']*)'')')) {
            $value = if ($match.Groups[2].Success) { $match.Groups[2].Value } else { $match.Groups[3].Value }
            $attribute[$match.Groups[1].Value] = [Net.WebUtility]::HtmlDecode($value)
        }
        $name = $attribute['name']
        if (-not $name) { continue }
        $fields[$name] = $attribute['type']
        if ($attribute['type'] -eq 'hidden' -or $name -eq $submitField) { $body[$name] = [string]$attribute['value'] }
    }
    if (-not $body.ContainsKey('__VIEWSTATE') -or $fields[$userField] -ne 'text' -or
        $fields[$passwordField] -ne 'password' -or $fields[$submitField] -ne 'submit') {
        throw 'ADLINK 登录表单字段已变更，请使用浏览器登录。'
    }

    $payload = $null
    try {
        $body[$userField] = $Email
        $body[$passwordField] = $Password
        $encodedFields = foreach ($field in $body.GetEnumerator()) {
            '{0}={1}' -f [Net.WebUtility]::UrlEncode([string]$field.Key), [Net.WebUtility]::UrlEncode([string]$field.Value)
        }
        $payload = [Text.Encoding]::UTF8.GetBytes(($encodedFields -join '&'))
        try {
            $request = [Net.HttpWebRequest][Net.WebRequest]::Create($submitUrl)
            $request.Method = 'POST'
            $request.AllowAutoRedirect = $false
            $request.ContentType = 'application/x-www-form-urlencoded'
            $request.ContentLength = $payload.Length
            $request.CookieContainer = $Session.Cookies
            $request.UserAgent = $Session.UserAgent
            $request.Referer = $loginPage.AbsoluteUri
            $request.Timeout = 60000
            $request.ReadWriteTimeout = 60000
            $stream = $request.GetRequestStream()
            try { $stream.Write($payload, 0, $payload.Length) } finally { $stream.Dispose() }
            $response = $request.GetResponse()
            $response.Dispose()
        } catch {
            throw '无法提交 ADLINK 登录表单，请检查网络或在浏览器登录。'
        }
    } finally {
        $body.Clear()
        $encodedFields = $null
        if ($payload) { [Array]::Clear($payload, 0, $payload.Length) }
    }
}

function Save-AdlinkDriver {
    param([uri]$Catalog, [uri]$Url, $Session, [string]$File, [long]$Size)

    $partial = "$File.$([guid]::NewGuid().ToString('N')).partial"
    try {
        for ($redirect = 0; $redirect -le 8; $redirect++) {
            if ($Url.Scheme -ne 'https' -or $Url.Port -ne 443 -or $Url.UserInfo) {
                throw '官网返回了无效的 HTTPS 下载地址。'
            }
            if ($Url.AbsolutePath -match '^/Member/') {
                throw [System.Security.Authentication.AuthenticationException]::new('ADLINK 下载要求重新登录。')
            }
            $request = [Net.HttpWebRequest][Net.WebRequest]::Create($Url)
            $request.AllowAutoRedirect = $false
            if ($Url.Authority -eq $Catalog.Authority) { $request.CookieContainer = $Session.Cookies }
            $request.UserAgent = $Session.UserAgent
            $request.Referer = $Catalog.AbsoluteUri
            $request.Timeout = 30000
            $request.ReadWriteTimeout = 30000
            $response = $request.GetResponse()
            try {
                if ([int]$response.StatusCode -in 301, 302, 303, 307, 308) {
                    $Url = [uri]::new($Url, $response.Headers['Location'])
                    continue
                }
                if ($response.StatusCode -ne [Net.HttpStatusCode]::OK -or
                    $response.ContentType -match '^(text/|application/(json|xhtml))' -or
                    ($response.ContentLength -ge 0 -and $response.ContentLength -ne $Size)) {
                    throw '官网返回的驱动文件类型或大小与目录不符。'
                }
                $inputStream = $response.GetResponseStream()
                try {
                    $outputStream = [IO.File]::Open($partial, [IO.FileMode]::CreateNew)
                    try {
                        $buffer = [byte[]]::new(128KB)
                        $downloaded = 0L
                        $elapsed = [Diagnostics.Stopwatch]::StartNew()
                        Write-Output "下载进度 0%（0 / $Size 字节）"
                        while (($bytesRead = $inputStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                            $downloaded += $bytesRead
                            if ($downloaded -gt $Size) { throw '下载文件大小超过官网目录值。' }
                            $outputStream.Write($buffer, 0, $bytesRead)
                            if ($elapsed.ElapsedMilliseconds -ge 500 -and $downloaded -lt $Size) {
                                $percent = [math]::Floor(100.0 * $downloaded / $Size)
                                Write-Output "下载进度 $percent%（$downloaded / $Size 字节）"
                                $elapsed.Restart()
                            }
                        }
                    } finally { $outputStream.Dispose() }
                } finally { $inputStream.Dispose() }
                if ($downloaded -ne $Size) { throw '下载文件大小与官网目录不符。' }
                [IO.File]::Move($partial, $File)
                Write-Output "下载进度 100%（$Size / $Size 字节）"
                return
            } finally { $response.Dispose() }
        }
        throw '官网下载地址重定向次数过多。'
    } finally {
        [IO.File]::Delete($partial)
    }
}

try {
    if ($Install -and -not (Test-IsAdmin)) { throw [UnauthorizedAccessException]::new("请以管理员身份启动维护工具，再下载并安装驱动。") }
    [Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
    $credentials = ConvertFrom-Json -InputObject ([Console]::In.ReadToEnd())
    if (-not $credentials.email -or -not $credentials.password) { throw '请输入 ADLINK 登录邮箱和密码。' }
    $models = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '..\..\支持产品.psd1')
    if (-not $models.ContainsKey($Model) -or $PackageId -le 0) { throw '无效的 ADLINK 型号或驱动包。' }

    $id = [int]$models[$Model]
    $origin = [uri]'https://www.adlinktech.com.cn/'
    $catalog = [uri]::new($origin, "/Products/DownloadSoftwareDriver.aspx?lang=zh_cn&pdNo=$id&kind=DR")
    $endpoint = [uri]::new($origin, '/Products/DownloadSoftData.ashx')
    $session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    $encodedCategory = [uri]::EscapeDataString($Category)
    $query = "$($endpoint.AbsoluteUri)?pdNo=$id&kind=DR&OS=$encodedCategory&lang=zh_cn&MainCategory="
    $content = (Invoke-WebRequest -Uri $query -WebSession $session -UseBasicParsing -TimeoutSec 25).Content
    $item = if (-not [string]::IsNullOrWhiteSpace($content)) {
        $items = ConvertFrom-Json -InputObject $content
        $items | Where-Object { $_.ID -eq $PackageId } | Select-Object -First 1
    }
    if ($null -eq $item) { throw '官网目录找不到此驱动，请重新查询。' }
    $size = [long]$item.FileSize
    $name = [IO.Path]::GetFileName([string]$item.FileName)
    if ($size -le 0 -or -not $name -or $name.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0 -or
        $name -match '^(?i)(CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])(?:\.|$)' -or
        $name.EndsWith('.') -or $name.EndsWith(' ')) {
        throw '官网目录返回了无效的驱动文件信息。'
    }
    $directory = [IO.Directory]::CreateDirectory($Destination).FullName
    $file = Join-Path $directory $name
    if (Test-Path -LiteralPath $file) { throw "目标文件已存在：$file。请选择其他目录。" }

    Write-Output '正在登录 ADLINK 官网…'
    try {
        Connect-AdlinkAccount -Origin $origin -ProductId $id -Session $session -Email $credentials.email -Password $credentials.password
    } finally {
        $credentials = $null
    }
    $html = (Invoke-WebRequest -Uri $catalog -WebSession $session -UseBasicParsing -TimeoutSec 25).Content
    $login = [regex]::Match($html, '(?is)<input\b[^>]*\bid\s*=\s*["'']CPContens_hf_IsLogin["''][^>]*>')
    if ($login.Value -notmatch '\bvalue\s*=\s*["'']Y["'']') {
        throw [System.Security.Authentication.AuthenticationException]::new('ADLINK 未确认登录成功。请核对邮箱和密码，或在官网完成账户验证后重试。')
    }
    Write-Output 'ADLINK 官网登录成功，正在连接下载服务器…'
    $download = [uri]"$($endpoint.AbsoluteUri)?pdNo=$id&type=DR&id=$PackageId&isLogin=Y&lang=zh_cn&MainCategory="
    Save-AdlinkDriver -Catalog $catalog -Url $download -Session $session -File $file -Size $size
    $data = @{ path = $file; size_bytes = $size; id = $PackageId }
    if ($Install) {
        try {
            . (Join-Path $PSScriptRoot '..\common\logger.ps1')
            . (Join-Path $PSScriptRoot 'driver-package-install.ps1')
            $logFile = Get-MaintenanceLogPath 'driver-package-install.log'
            $package = Get-Item -LiteralPath $file -Force
            if ($package -isnot [IO.FileInfo] -or $package.Extension -notin '.zip', '.msi', '.exe' -or
                $package.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
                throw '该驱动包无法自动安装。请选择官网提供的安装方式。'
            }
            $result = Install-OfflineDriverPackage -Package $package
            $data.reboot_required = $result.reboot_required
            if ($result.status -ne 'processed') { throw $result.message }
        } catch {
            Write-JsonError -Message "驱动已下载到 $file，安装未完成。$($_.Exception.Message)" -ErrorCode 'DRIVER_INSTALL_INCOMPLETE' -Data $data
            exit 1
        }
        Write-JsonOutput -Success $true -Message "已下载安装并处理驱动包：$($package.Name)。" -Data $data
    } else {
        Write-JsonOutput -Success $true -Message "驱动已下载到 $file" -Data $data
    }
} catch [UnauthorizedAccessException] {
    Write-JsonError -Message $_.Exception.Message -ErrorCode 'PERMISSION_DENIED'
    exit 1
} catch [System.Security.Authentication.AuthenticationException] {
    Write-JsonError -Message $_.Exception.Message -ErrorCode 'ADLINK_LOGIN_FAILED'
    exit 1
} catch {
    Write-JsonError -Message $_.Exception.Message -ErrorCode 'DRIVER_DOWNLOAD_FAILED'
    exit 1
}
