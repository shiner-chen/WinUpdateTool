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
}
