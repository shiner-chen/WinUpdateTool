
BeforeAll {
    . (Join-Path $PSScriptRoot '..\..\scripts\patch\patch-catalog.ps1')
}

Describe 'Microsoft Update Catalog packages' {
    It 'uses exact identity before considering the KB and Windows build' {
        $rows = @(
            @{ id='11111111-1111-1111-1111-111111111111'; title='Windows 11 for x64-based Systems (KB5132061) (26200.9974)' }
            @{ id='22222222-2222-2222-2222-222222222222'; title='Windows 11 for arm64-based Systems (KB5132061) (26200.9974)' }
            @{ id='33333333-3333-3333-3333-333333333333'; title='Windows 11 for x64-based Systems (KB5132061) (26100.9974)' }
        )
        (Find-PatchCatalogEntry $rows $rows[1].id 'KB5132061' '26200.9974' 'arm64').id | Should -Be $rows[1].id
        (Find-PatchCatalogEntry $rows '44444444-4444-4444-4444-444444444444' 'KB5132061' '26200.9974' 'x64').id | Should -Be $rows[0].id
        { Find-PatchCatalogEntry ($rows + $rows[0]) '44444444-4444-4444-4444-444444444444' 'KB5132061' '26200.9974' 'x64' } | Should -Throw
    }

    It 'keeps prerequisite installers and rejects unverifiable or foreign payloads' {
        $dialog = @'
downloadInformation[0].files[0].url = 'https://catalog.sf.dl.delivery.mp.microsoft.com/files/windows11.0-kb5132061-x64.msu';
downloadInformation[0].files[0].sha256 = 'iWak6iA1GcDggtwRk1gLcj7IbiG9cgCayXgegBSueYs=';
downloadInformation[0].files[1].url = 'https://catalog.sf.dl.delivery.mp.microsoft.com/files/windows11.0-kb5043080-x64.msu';
downloadInformation[0].files[1].sha256 = 'gZYyYQoQGvEccpB/sT/wW1+0IiwOJj7poDvMHR1fJqQ=';
'@
        $files = @(Get-PatchCatalogFiles $dialog)
        $files.Count | Should -Be 2
        $files[1].name | Should -Be 'windows11.0-kb5043080-x64.msu'
        $files[0].sha256 | Should -Be '8966A4EA203519C0E082DC1193580B723EC86E21BD72009AC9781E8014AE798B'
        { Get-PatchCatalogFiles ($dialog.Replace('catalog.sf.dl.delivery.mp.microsoft.com', 'example.invalid')) } | Should -Throw
        { Get-PatchCatalogFiles ($dialog.Replace(".files[1].sha256", ".files[1].digest")) } | Should -Throw
    }
}
