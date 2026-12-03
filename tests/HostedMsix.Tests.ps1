BeforeAll {
    . (Join-Path $PSScriptRoot '../scripts/Test-HostedMsix.ps1') -OutputDirectory $TestDrive
}

Describe 'Hosted native identity observations' {
    It 'preserves the native result and restores the original query after tracing' {
        $module = New-Module {
            function Get-DesktopIdentity([string]$DesktopPath, [string]$DesktopAppId) {
                [pscustomobject]@{
                    State = 'Unknown'; Reason = 'InventoryIncomplete'; Reliable = $false
                    Kind = $null; Aumid = $DesktopAppId; ExecutablePath = $DesktopPath
                    PackageFamily = $null; Version = $null
                }
            }
        }
        $report = @{ NativeIdentityQueries = [Collections.Generic.List[object]]::new() }
        $original = & $module { ${function:Get-DesktopIdentity}.ToString() }
        try {
            Initialize-HostedIdentityTrace $module $report
            $result = & $module { Get-DesktopIdentity 'C:\synthetic\Desktop.exe' 'Synthetic!App' }
            $result.State | Should -Be 'Unknown'
            $result.Reliable | Should -BeFalse
            $report.NativeIdentityQueries.Count | Should -Be 1
            $report.NativeIdentityQueries[0].Reason | Should -Be 'InventoryIncomplete'
            $report.NativeIdentityQueries[0].Aumid | Should -Be 'Synthetic!App'
            $report.NativeIdentityQueries[0].ExecutablePath | Should -Be 'C:\synthetic\Desktop.exe'
        } finally {
            Restore-HostedIdentityQuery $module
            (& $module { ${function:Get-DesktopIdentity}.ToString() }) | Should -Be $original
            Remove-Module $module
        }
    }
}

Describe 'Hosted fixture post-exit configuration observations' {
    BeforeEach {
        $script:originalHome = $env:CODEX_HOME
        $script:originalActions = $env:GITHUB_ACTIONS
        $script:originalRunner = $env:RUNNER_ENVIRONMENT
        $env:CODEX_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:GITHUB_ACTIONS = 'true'
        $env:RUNNER_ENVIRONMENT = 'github-hosted'
        [void][IO.Directory]::CreateDirectory($env:CODEX_HOME)
        $script:module = Import-Module (Join-Path $PSScriptRoot '../src/CodexMode.psm1') -PassThru -Force
        $script:config = Join-Path $env:CODEX_HOME 'config.toml'
        [IO.File]::WriteAllText($script:config, "model_provider = 'openai'`nforced_login_method = 'chatgpt'`n")
        $context = @{
            MachineId = 'a' * 64
            UserSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            DefaultHome = $env:CODEX_HOME
        }
        $script:recovery = New-MsixReceipt $script:module $context
        $script:baseline = Get-HostedConfigFingerprint $script:module
        Mock Assert-MsixClosed {}
    }

    AfterEach {
        Remove-Module $script:module
        $env:CODEX_HOME = $script:originalHome
        $env:GITHUB_ACTIONS = $script:originalActions
        $env:RUNNER_ENVIRONMENT = $script:originalRunner
    }

    It 'records unrelated app settings after exit while preserving selected fields and state' {
        [IO.File]::AppendAllText($script:config, "`n[mcp_servers.synthetic]`ncommand = 'synthetic-only'`n")
        $observed = Update-HostedFixtureReceipt $module $recovery $baseline 'Synthetic!App'
        $observed.ConfigBytesChanged | Should -BeTrue
        $observed.ManagedSelectionMatches | Should -BeTrue
        $observed.SwitcherStateMatches | Should -BeTrue
        @($recovery.Data.Entries | Where-Object role -EQ config)[0].after_hash |
            Should -Be (Get-HostedConfigFingerprint $module).Hash
        [IO.File]::ReadAllText($script:config) | Should -Match 'synthetic-only'
        Should -Invoke Assert-MsixClosed -Times 1 -Exactly
    }

    It 'uses the planned commit when Desktop adds settings before the post-activation observation' {
        $before = [IO.File]::ReadAllBytes($script:config)
        $planned = Get-HostedConfigFingerprint $module 'GPT'
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($script:config)) |
            Should -Be ([Convert]::ToBase64String($before))
        & $module {
            $context = Get-ModeContext
            $plan = Get-SwitchPlan $context 'GPT'
            foreach ($write in $plan.Writes) { Write-AtomicFile $write.Before.Path $write.Bytes }
        }
        @($recovery.Data.Entries | Where-Object role -EQ config)[0].after_hash = $planned.Hash
        [IO.File]::AppendAllText($script:config, "`n[mcp_servers.synthetic]`ncommand = 'synthetic-only'`n")
        $lateObservation = Get-HostedConfigFingerprint $module
        $lateObservation.Hash | Should -Not -Be $planned.Hash
        { Update-HostedFixtureReceipt $module $recovery $lateObservation 'Synthetic!App' } |
            Should -Throw '*HostedBaselineMismatch*'
        $observed = Update-HostedFixtureReceipt $module $recovery $planned 'Synthetic!App'
        $observed.BeforeHash | Should -Be $planned.Hash
        $observed.AfterHash | Should -Be $lateObservation.Hash
        $observed.ManagedSelectionMatches | Should -BeTrue
        $observed.SwitcherStateMatches | Should -BeTrue
    }

    It 'rejects provider authentication changes against the planned commit' {
        $planned = Get-HostedConfigFingerprint $module 'GPT'
        & $module {
            $context = Get-ModeContext
            $plan = Get-SwitchPlan $context 'GPT'
            foreach ($write in $plan.Writes) { Write-AtomicFile $write.Before.Path $write.Bytes }
        }
        @($recovery.Data.Entries | Where-Object role -EQ config)[0].after_hash = $planned.Hash
        [IO.File]::WriteAllText($script:config, "model_provider = 'openai'`nforced_login_method = 'api'`n")
        { Update-HostedFixtureReceipt $module $recovery $planned 'Synthetic!App' } |
            Should -Throw '*HostedSelectionChanged*'
        @($recovery.Data.Entries | Where-Object role -EQ config)[0].after_hash | Should -Be $planned.Hash
    }

    It 'rejects changes to the selected model without adopting the new hash' {
        [IO.File]::AppendAllText($script:config, "model = 'unexpected-model'`n")
        { Update-HostedFixtureReceipt $module $recovery $baseline 'Synthetic!App' } |
            Should -Throw '*HostedSelectionChanged*'
        @($recovery.Data.Entries | Where-Object role -EQ config)[0].after_hash | Should -Be $baseline.Hash
    }

    It 'rejects changes to switcher-owned state' {
        [IO.File]::WriteAllText((Join-Path $env:CODEX_HOME 'mode-switcher/gpt-state.json'), '{}')
        { Update-HostedFixtureReceipt $module $recovery $baseline 'Synthetic!App' } |
            Should -Throw '*HostedStateChanged*'
    }

    It 'refuses receipt adoption outside a disposable hosted runner' {
        $env:RUNNER_ENVIRONMENT = 'self-hosted'
        { Update-HostedFixtureReceipt $module $recovery $baseline 'Synthetic!App' } |
            Should -Throw '*DisposableHostedRunnerRequired*'
        Should -Invoke Assert-MsixClosed -Times 0 -Exactly
    }
}

Describe 'Hosted MSIX process snapshot retries with synthetic inventory' {
    BeforeEach {
        $script:context = @{ SessionId = 2; UserSid = 'S-1-5-21-1-2-3-2002' }
        $script:identity = @{ ExecutablePath = 'C:\synthetic\Desktop.exe' }
        $script:started = [datetime]::UtcNow
        $script:report = @{ ProcessSnapshotRetries = [Collections.Generic.List[object]]::new() }
        $script:item = New-CimInstance -ClassName Win32_Process -ClientOnly -Property @{
            ProcessId = [uint32]12345; SessionId = [uint32]2
            ExecutablePath = 'C:\synthetic\Desktop.exe'; CreationDate = $script:started
        }
        $script:process = [pscustomobject]@{
            Id = 12345; SessionId = 2; Path = 'C:\synthetic\Desktop.exe'; StartTime = $script:started
        }
        $script:process | Add-Member ScriptMethod Dispose {}
        Mock Get-CimInstance { $script:item }
        Mock Invoke-CimMethod { [pscustomobject]@{ ReturnValue = 0; Sid = $script:context.UserSid } }
        Mock Get-Process { $script:process }
        Mock Start-Sleep {}
    }

    It 'retries the complete snapshot after a process owner query races with exit' {
        $script:ownerCalls = 0
        Mock Invoke-CimMethod {
            $script:ownerCalls++
            if ($script:ownerCalls -eq 1) { throw 'SyntheticExitedProcess' }
            [pscustomobject]@{ ReturnValue = 0; Sid = $script:context.UserSid }
        }
        $result = @(Get-HostedProcessSnapshot $context $identity $started $report)
        $result.Count | Should -Be 1
        $result[0].UserSid | Should -Be $context.UserSid
        $report.ProcessSnapshotRetries.Count | Should -Be 1
        $report.ProcessSnapshotRetries[0].Code | Should -Be 'ProcessOwnerUnavailable'
        Should -Invoke Get-CimInstance -Times 2 -Exactly
    }

    It 'bounds persistent enumeration failures and returns a specific code' {
        Mock Get-CimInstance { throw 'SyntheticEnumerationFailure' }
        { Get-HostedProcessSnapshot $context $identity $started $report } |
            Should -Throw '*ProcessEnumerationUnavailable*'
        Should -Invoke Get-CimInstance -Times 5 -Exactly
        Should -Invoke Get-Process -Times 0 -Exactly
    }

    It 'fails safely when owner access remains unavailable' {
        Mock Invoke-CimMethod { [pscustomobject]@{ ReturnValue = 2; Sid = $null } }
        { Get-HostedProcessSnapshot $context $identity $started $report } |
            Should -Throw '*ProcessOwnerUnavailable*'
        Should -Invoke Invoke-CimMethod -Times 5 -Exactly
        Should -Invoke Get-Process -Times 0 -Exactly
    }

    It 'rejects the wrong owner without retrying or returning a process' {
        Mock Invoke-CimMethod { [pscustomobject]@{ ReturnValue = 0; Sid = 'S-1-5-21-1-2-3-1001' } }
        { Get-HostedProcessSnapshot $context $identity $started $report } |
            Should -Throw '*OwnedTestProcessRequired*'
        Should -Invoke Get-CimInstance -Times 1 -Exactly
        Should -Invoke Get-Process -Times 0 -Exactly
    }

    It 'rejects PID reuse between CIM and native process inspection' {
        $script:process.StartTime = $started.AddSeconds(1)
        { Get-HostedProcessSnapshot $context $identity $started $report } |
            Should -Throw '*OwnedTestProcessRequired*'
    }

    It 'omits a process that has exited before native process inspection' {
        Mock Get-Process { $null }
        @(Get-HostedProcessSnapshot $context $identity $started $report).Count | Should -Be 0
    }

    It 'does not trust a matching name with a different executable path' {
        $script:item.ExecutablePath = 'C:\unrelated\Desktop.exe'
        @(Get-HostedProcessSnapshot $context $identity $started $report).Count | Should -Be 0
        Should -Invoke Invoke-CimMethod -Times 0 -Exactly
    }

    It 'records an already exited test Desktop without an empty-array property error' {
        $script:report.NormalExitAttempts = [Collections.Generic.List[object]]::new()
        Mock Get-HostedProcessSnapshot {}
        $module = New-Module { function Wait-DesktopExit {} }
        try {
            Close-HostedTestDesktop $module $context $identity $started $report
            $report.NormalExitAttempts.Count | Should -Be 1
            $report.NormalExitAttempts[0].ProcessIds.Count | Should -Be 0
            $report.NormalExitAttempts[0].ExitVerified | Should -BeTrue
            $report.NormalExitAttempts[0].QuitRequested | Should -BeFalse
            $report.NormalExitAttempts[0].FailureCode | Should -BeNullOrEmpty
        } finally { Remove-Module $module }
    }
}
