#Requires -Version 5.1
<#
.SYNOPSIS
    管理员权限检查模块
.DESCRIPTION
    检查当前是否以管理员身份运行，如果不是则提示用户
#>

function Assert-Admin {
    <#
    .SYNOPSIS
        检查是否以管理员身份运行
    .DESCRIPTION
        检查当前 PowerShell 会话是否具有管理员权限，如果没有则抛出错误
    .EXAMPLE
        Assert-Admin
    #>
    [CmdletBinding()]
    param()

    $currentPrincipal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    $isAdmin = $currentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

    if (-not $isAdmin) {
        throw [UnauthorizedAccessException]::new("修改电源设置需要管理员权限。请以管理员身份启动维护工具。")
    }

    return $true
}

function Test-IsAdmin {
    <#
    .SYNOPSIS
        测试是否为管理员（不抛出错误）
    .DESCRIPTION
        返回布尔值表示是否具有管理员权限
    .EXAMPLE
        if (Test-IsAdmin) { Write-Host "是管理员" }
    #>
    [CmdletBinding()]
    param()

    $currentPrincipal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $currentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# dot-source 加载时无需 Export-ModuleMember
