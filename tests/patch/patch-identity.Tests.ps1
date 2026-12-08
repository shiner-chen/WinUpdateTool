BeforeAll {
    $root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSCommandPath))
    . (Join-Path $root 'scripts\patch\patch-identity.ps1')
}

Describe 'Windows patch identity and results' {
    It 'normalizes and deduplicates KB identifiers' {
        $result = @(Get-PatchSelection 'kb5034441,KB5034441,KB5040001')
        $result.Count | Should -Be 2
        $result[0] | Should -Be 'KB5034441'
        $result[1] | Should -Be 'KB5040001'
    }

    It 'rejects empty or ambiguous package selections' {
        { Get-PatchSelection '' } | Should -Throw
        { Get-PatchSelection 'all,KB5034441' } | Should -Throw
        { Get-PatchSelection 'KB1' } | Should -Throw
    }

    It 'distinguishes installed, skipped and reboot-pending return codes' {
        (Get-OfflinePatchResult 0).status | Should -Be 'installed'
        (Get-OfflinePatchResult 3010).reboot_required | Should -Be $true
        (Get-OfflinePatchResult 0x00240006).status | Should -Be 'already_installed'
        (Get-OfflinePatchResult 0x80240017).status | Should -Be 'not_applicable'
        (Get-OfflinePatchResult 0x80242014).status | Should -Be 'pending_reboot'
        (Get-OfflinePatchResult 5).status | Should -Be 'failed'
    }

    It 'counts files inside an exported Windows Update cache with a path longer than 260 characters' {
        $testRoot = (Resolve-Path -LiteralPath 'TestDrive:\').ProviderPath
        $cache = Join-Path $testRoot 'patch'
        $extendedCache = '\\?\' + $cache
        $deep = $extendedCache + '\' + ('a' * 120) + '\' + ('b' * 120)
        try {
            [void][IO.Directory]::CreateDirectory($deep)
            [IO.File]::WriteAllText($deep + '\payload.bin', 'payload')
            (Get-PatchCacheFileCount $cache) | Should -Be 1
        } finally {
            if ([IO.Directory]::Exists($extendedCache)) { [IO.Directory]::Delete($extendedCache, $true) }
        }
    }
}
