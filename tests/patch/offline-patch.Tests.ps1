
BeforeAll {
    $installer = Join-Path $PSScriptRoot '..\..\scripts\patch\offline-patch.ps1'
    $directory = (Resolve-Path -LiteralPath 'TestDrive:\').ProviderPath
}

Describe 'Offline patch installation' {
    It 'skips when the directory is absent or contains no MSU or CAB files' {
        Mock Start-Process { throw 'Unexpected installer call' }
        New-Item -Path (Join-Path $directory 'readme.txt') -ItemType File | Out-Null
        foreach ($path in @($directory, (Join-Path $directory 'missing'))) {
            $result = & $installer -Directory $path | ConvertFrom-Json
            $result.success | Should -BeTrue
            $result.data.no_packages | Should -BeTrue
            $result.message | Should -Match '离线补丁目录中没有发现可以安装的补丁包'
        }
        Should -Invoke Start-Process -Times 0 -Exactly
    }
}
