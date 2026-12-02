#Requires -Modules Pester

BeforeAll {
    # 导入被测试的模块
    $testDir = Split-Path -Parent $PSCommandPath
    . (Join-Path $testDir "../../scripts/common/logger.ps1")

    # 准备测试环境
    $script:TestLogFile = Join-Path $TestDrive "test_log.txt"
}

Describe "Write-Log" {
    BeforeEach {
        # 每个测试前清空日志文件
        if (Test-Path $script:TestLogFile) {
            Remove-Item $script:TestLogFile -Force
        }
    }

    Context "日志写入" {
        It "应该创建日志文件" {
            Write-Log -LogFile $script:TestLogFile -Level INFO -Message "Test message"

            Test-Path $script:TestLogFile | Should -Be $true
        }

        It "应该写入正确的日志格式" {
            Write-Log -LogFile $script:TestLogFile -Level INFO -Message "Test message"

            $content = Get-Content $script:TestLogFile
            $content | Should -Match '\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\] \[INFO\]  Test message'
        }

        It "应该支持多个日志级别" {
            Write-Log -LogFile $script:TestLogFile -Level INFO -Message "Info message"
            Write-Log -LogFile $script:TestLogFile -Level OK -Message "OK message"
            Write-Log -LogFile $script:TestLogFile -Level WARN -Message "Warning message"
            Write-Log -LogFile $script:TestLogFile -Level ERROR -Message "Error message"

            $content = Get-Content $script:TestLogFile
            $content.Count | Should -Be 4
            $content[0] | Should -Match '\[INFO\]'
            $content[1] | Should -Match '\[OK\]'
            $content[2] | Should -Match '\[WARN\]'
            $content[3] | Should -Match '\[ERROR\]'
        }

        It "应该追加写入而不是覆盖" {
            Write-Log -LogFile $script:TestLogFile -Level INFO -Message "First message"
            Write-Log -LogFile $script:TestLogFile -Level INFO -Message "Second message"

            $content = Get-Content $script:TestLogFile
            $content.Count | Should -Be 2
        }
    }

    Context "参数验证" {
        It "应该只接受有效的日志级别" {
            { Write-Log -LogFile $script:TestLogFile -Level INVALID -Message "Test" } |
                Should -Throw
        }

        It "应该要求提供 Message 参数" {
            { Write-Log -LogFile $script:TestLogFile -Level INFO } |
                Should -Throw
        }
    }
}

Describe "Write-Section" {
    BeforeEach {
        if (Test-Path $script:TestLogFile) {
            Remove-Item $script:TestLogFile -Force
        }
    }

    Context "分隔符输出" {
        It "应该写入带分隔符的标题" {
            Write-Section -LogFile $script:TestLogFile -Title "Test Section"

            $content = Get-Content $script:TestLogFile
            $content | Should -Match "===== Test Section ====="
        }
    }
}
