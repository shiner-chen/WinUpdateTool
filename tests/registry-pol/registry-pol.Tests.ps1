#Requires -Modules Pester

BeforeAll {
    $here = Split-Path -Parent $PSCommandPath
    $root = Split-Path -Parent (Split-Path -Parent $here)
    . "$root/scripts/registry-pol/pol-reader.ps1"
    . "$root/scripts/registry-pol/pol-remover.ps1"
    . "$root/scripts/registry-pol/pol-writer.ps1"
    . "$root/scripts/registry-pol/gpt-updater.ps1"

    $script:TempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("pol-test-" + [guid]::NewGuid().ToString('N'))
    New-Item -Path $script:TempDir -ItemType Directory -Force | Out-Null
}

AfterAll {
    if (Test-Path $script:TempDir) { Remove-Item $script:TempDir -Recurse -Force }
}

Describe "pol-reader" {
    It "Get-RegPolContent 在文件不存在时返回 8 字节标准头" {
        $bytes = Get-RegPolContent -PolFile (Join-Path $script:TempDir 'nonexist.pol')
        $bytes.Length | Should -Be 8
        $bytes[0] | Should -Be 0x50   # 'P'
        $bytes[1] | Should -Be 0x52   # 'R'
        $bytes[2] | Should -Be 0x65   # 'e'
        $bytes[3] | Should -Be 0x67   # 'g'
    }

    It "Get-RegPolContent 读取已有文件内容" {
        $file = Join-Path $script:TempDir 'exists.pol'
        [System.IO.File]::WriteAllBytes($file, [byte[]](1,2,3,4))
        $bytes = Get-RegPolContent -PolFile $file
        $bytes.Length | Should -Be 4
    }
}

Describe "pol-writer / pol-remover" {
    BeforeEach {
        $script:PolFile = Join-Path $script:TempDir "test-$([guid]::NewGuid().ToString('N')).pol"
    }

    AfterEach {
        if (Test-Path $script:PolFile) { Remove-Item $script:PolFile -Force }
    }

    It "Write-RegPolRecord 写入后文件存在且长度 > 8" {
        Write-RegPolRecord -Key 'SOFTWARE\Policies\Test' -ValueName 'Setting' -Type 4 `
            -Data ([BitConverter]::GetBytes([uint32]1)) -PolFile $script:PolFile
        Test-Path $script:PolFile | Should -Be $true
        ([System.IO.File]::ReadAllBytes($script:PolFile)).Length | Should -BeGreaterThan 8
    }

    It "写入的记录可被 Read-RegPolRecords 解析" {
        Write-RegPolRecord -Key 'SOFTWARE\Policies\Test' -ValueName 'Setting' -Type 4 `
            -Data ([BitConverter]::GetBytes([uint32]1)) -PolFile $script:PolFile

        $records = Read-RegPolRecords -Bytes (Get-RegPolContent -PolFile $script:PolFile)
        $records.Count | Should -Be 1
        $records[0].Key       | Should -Be 'SOFTWARE\Policies\Test'
        $records[0].ValueName | Should -Be 'Setting'
        $records[0].Type      | Should -Be 4
    }

    It "重复写入同 Key+ValueName 不产生重复记录" {
        Write-RegPolRecord -Key 'SOFTWARE\Policies\Test' -ValueName 'Setting' -Type 4 `
            -Data ([BitConverter]::GetBytes([uint32]1)) -PolFile $script:PolFile
        Write-RegPolRecord -Key 'SOFTWARE\Policies\Test' -ValueName 'Setting' -Type 4 `
            -Data ([BitConverter]::GetBytes([uint32]2)) -PolFile $script:PolFile

        $records = Read-RegPolRecords -Bytes (Get-RegPolContent -PolFile $script:PolFile)
        $records.Count | Should -Be 1
    }

    It "写入多个不同记录后文件包含全部" {
        Write-RegPolRecord -Key 'SOFTWARE\Policies\Test' -ValueName 'A' -Type 4 `
            -Data ([BitConverter]::GetBytes([uint32]1)) -PolFile $script:PolFile
        Write-RegPolRecord -Key 'SOFTWARE\Policies\Other' -ValueName 'B' -Type 1 `
            -Data ([System.Text.Encoding]::Unicode.GetBytes("x`0")) -PolFile $script:PolFile

        $records = Read-RegPolRecords -Bytes (Get-RegPolContent -PolFile $script:PolFile)
        $records.Count | Should -Be 2
    }

    It "Remove-RegPolRecord 删除指定记录、保留其他记录" {
        Write-RegPolRecord -Key 'SOFTWARE\Policies\Test'  -ValueName 'A' -Type 4 `
            -Data ([BitConverter]::GetBytes([uint32]1)) -PolFile $script:PolFile
        Write-RegPolRecord -Key 'SOFTWARE\Policies\Other' -ValueName 'B' -Type 4 `
            -Data ([BitConverter]::GetBytes([uint32]2)) -PolFile $script:PolFile

        $bytes   = Get-RegPolContent -PolFile $script:PolFile
        $records = Read-RegPolRecords -Bytes $bytes
        $records.Count | Should -Be 2

        $bytes = Remove-RegPolRecord -Bytes $bytes -Key 'SOFTWARE\Policies\Test' -ValueName 'A'
        $records = Read-RegPolRecords -Bytes $bytes
        $records.Count | Should -Be 1
        $records[0].Key | Should -Be 'SOFTWARE\Policies\Other'
    }

    It "Remove-RegPolRecord 处理仅有头部的字节数组时不报错" {
        $header = [byte[]](0x50,0x52,0x65,0x67,0x01,0x00,0x00,0x00)
        $result = Remove-RegPolRecord -Bytes $header -Key 'X' -ValueName 'Y'
        $result | Should -Be $header
    }

    It "原样保留带有分隔符和奇数字节数的二进制记录" {
        $key = 'SOFTWARE\Policies\Test'
        $binary = [byte[]](0x5d, 0, 0x3b)
        Write-RegPolRecord -Key $key -ValueName 'Binary' -Type 3 -Data $binary -PolFile $script:PolFile
        $previous = [IO.File]::ReadAllBytes($script:PolFile)
        Write-RegPolRecord -Key $key -ValueName 'Other' -Type 4 -Data ([byte[]](1,0,0,0)) -PolFile $script:PolFile
        $bytes = [IO.File]::ReadAllBytes($script:PolFile)
        $records = Read-RegPolRecords -Bytes $bytes
        $records.Count | Should -Be 2
        $records[0].Size | Should -Be 3
        $kept = Remove-RegPolRecord -Bytes $bytes -Key $key -ValueName 'other'
        [BitConverter]::ToString([byte[]]$kept) | Should -Be ([BitConverter]::ToString($previous))
        $remaining = Remove-RegPolRecord -Bytes $bytes -Key $key -ValueName 'binary'
        (Read-RegPolRecords -Bytes $remaining)[0].ValueName | Should -Be 'Other'
    }

    It "拒绝向截断的策略文件写入" {
        $bad = [byte[]](0x50,0x52,0x65,0x67,1,0,0,0,0x5b,0)
        [IO.File]::WriteAllBytes($script:PolFile, $bad)
        { Write-RegPolRecord -Key 'X' -ValueName 'Y' -Type 4 -Data ([byte[]](1,0,0,0)) -PolFile $script:PolFile } | Should -Throw
        [BitConverter]::ToString([IO.File]::ReadAllBytes($script:PolFile)) | Should -Be ([BitConverter]::ToString($bad))
    }

    It "Remove-RegPolFile 删除存在的 pol 文件" {
        $file = Join-Path $script:TempDir 'to-delete.pol'
        [System.IO.File]::WriteAllBytes($file, [byte[]](1))
        Remove-RegPolFile -PolFile $file
        Test-Path $file | Should -Be $false
    }
}

Describe "gpt-updater" {
    BeforeEach {
        $script:GptFile = Join-Path $script:TempDir "gpt-$([guid]::NewGuid().ToString('N')).ini"
    }

    AfterEach {
        if (Test-Path $script:GptFile) { Remove-Item $script:GptFile -Force }
    }

    It "文件不存在时创建包含 [General] 的 gpt.ini" {
        Update-GptIni -CseGuids @() -GptFile $script:GptFile
        Test-Path $script:GptFile | Should -Be $true
        (Get-Content $script:GptFile) -contains '[General]' | Should -Be $true
    }

    It "登记的 CSE 出现在 gPCMachineExtensionNames 中" {
        $cse = '{4BCD6CDE-777B-48B6-9804-43568E23545D}'
        Update-GptIni -CseGuids @($cse) -GptFile $script:GptFile
        $content = Get-Content $script:GptFile -Raw
        $content | Should -Match $cse
        # 注册表 CSE 也必须存在
        $content | Should -Match '35378EAC-683F-11D2-A89A-00C04FBBCFA2'
    }

    It "连续调用两次，版本号递增" {
        Update-GptIni -CseGuids @() -GptFile $script:GptFile
        $v1 = [int]((Get-Content $script:GptFile | Where-Object { $_ -match '^Version=' }) -replace 'Version=','')

        Update-GptIni -CseGuids @() -GptFile $script:GptFile
        $v2 = [int]((Get-Content $script:GptFile | Where-Object { $_ -match '^Version=' }) -replace 'Version=','')

        $v2 | Should -Be ($v1 + 1)
    }

    It "保留 gpt.ini 中的其他配置行" {
        Set-Content -Path $script:GptFile -Value @('[General]', 'Version=5', 'DisplayName=Local Group Policy', 'SomethingElse=1')
        Update-GptIni -CseGuids @() -GptFile $script:GptFile
        $content = Get-Content $script:GptFile
        $content -contains 'DisplayName=Local Group Policy' | Should -Be $true
        $content -contains 'SomethingElse=1' | Should -Be $true
    }
}
