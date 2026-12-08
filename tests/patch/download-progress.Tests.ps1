
BeforeAll {
    . (Join-Path $PSScriptRoot '..\..\scripts\patch\download-progress.ps1')
}

Describe 'Windows Update download progress' {
    It 'reports changing percentages and returns the original download result' {
        Mock Start-Sleep {}
        $job = [pscustomobject]@{ IsCompleted = $false; Cleaned = $false; Read = 0 }
        $job | Add-Member ScriptMethod GetProgress {
            $this.Read++
            $this.IsCompleted = $this.Read -eq 5
            if ($this.Read -eq 2) { throw 'Progress not ready' }
            $percent = @(0, 0, 28, 28, 95)[$this.Read - 1]
            $total = if ($this.Read -eq 1) { 0 } else { 1000 }
            [pscustomobject]@{ PercentComplete = $percent; TotalBytesToDownload = $total }
        }
        $job | Add-Member ScriptMethod RequestAbort { $this.IsCompleted = $true }
        $job | Add-Member ScriptMethod CleanUp { $this.Cleaned = $true }
        $downloader = [pscustomobject]@{ Job = $job; Completed = $false }
        $downloader | Add-Member ScriptMethod BeginDownload {
            param($progress, $completed, $state)
            if ($null -eq $progress -or $null -eq $completed) { throw 'Missing COM callbacks' }
            $this.Job
        }
        $downloader | Add-Member ScriptMethod EndDownload {
            param($ended)
            if (!$ended.IsCompleted) { throw 'Download has not completed' }
            $this.Completed = $true
            [pscustomobject]@{ ResultCode = 3 }
        }

        $percentages = [Collections.Generic.List[int]]::new()
        $result = Invoke-WindowsUpdateDownload -Downloader $downloader -OnProgress { param($percent) $percentages.Add($percent) }

        ($percentages -join ',') | Should -Be '28,95'
        $result.ResultCode | Should -Be 3
        $downloader.Completed | Should -BeTrue
        $job.Cleaned | Should -BeTrue
    }
}
