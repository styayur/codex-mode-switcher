BeforeAll {
    Import-Module (Join-Path (Split-Path $PSScriptRoot) 'src/CodexMode.psm1')
    $script:OriginalHome = $env:CODEX_HOME
    $script:Entry = Join-Path (Split-Path $PSScriptRoot) 'codex-mode.ps1'
    $script:Fixture = @'
model_provider = "custom"
model = "custom-test"
model_reasoning_effort = "low"
sandbox_mode = "workspace-write"
[model_providers.custom]
name = "Synthetic provider"
base_url = "https://example.invalid/v1"
wire_api = "responses"
env_key = "SYNTHETIC_PROVIDER_CREDENTIAL"
[mcp_servers.example]
command = "synthetic-mcp"
'@
}
AfterAll { $env:CODEX_HOME = $script:OriginalHome }

Describe 'Desktop Controller and transaction boundaries' {
    BeforeEach {
        $env:CODEX_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [IO.Directory]::CreateDirectory($env:CODEX_HOME) | Out-Null
        $script:Config = Join-Path $env:CODEX_HOME 'config.toml'
        [IO.File]::WriteAllText($script:Config, $script:Fixture)
        $script:Activated = $false
        Mock Get-DesktopIdentity -ModuleName CodexMode {
            [pscustomobject]@{ State = 'Installed'; Reason = 'Synthetic'; Reliable = $true; Kind = 'Win32'
                ExecutablePath = 'C:\synthetic\Desktop.exe'; AllExecutablePaths = @('C:\synthetic\Desktop.exe')
                Aumid = $null; PackageFamily = $null; Version = 'test'; ActivationMethod = 'CreateProcess' }
        }
        Mock Get-DesktopState -ModuleName CodexMode {
            [pscustomobject]@{ State = if ($script:Activated) { 'Running' } else { 'Ready' }
                Reliable = $true; ProcessIds = @(); TaskActivity = 'Unknown' }
        }
        Mock Request-DesktopActivation -ModuleName CodexMode { $script:Activated = $true; return 777 }
        Mock Get-ActivationProcessEvidence -ModuleName CodexMode {
            [pscustomobject]@{ State = 'Exited'; Reliable = $true; Reason = 'ActivationPidExited'; ProcessId = 777 }
        }
        Mock Test-InteractiveConsole -ModuleName CodexMode { $true }
        Mock Confirm-DesktopTasksStopped -ModuleName CodexMode { $true }
    }

    It 'commits and launches an installed stopped Desktop without claiming provider loading' {
        $result = Invoke-CodexMode GPT -Launch -NonInteractive -TasksStopped
        $result.State | Should -Be 'LaunchVerified'
        $result.Committed | Should -BeTrue
        $result.ProviderLoaded | Should -Be 'NotVerified'
        $result.Stages.IndexOf('ReleaseLock') | Should -BeLessThan $result.Stages.IndexOf('LaunchRequested')
        Should -Invoke Request-DesktopActivation -ModuleName CodexMode -Times 1 -Exactly
    }
    It 'preserves native GPT model and reasoning through GPT-custom-GPT' {
        (Invoke-CodexMode Init).State | Should -Be 'SwitchCommitted'
        [IO.File]::WriteAllText($script:Config, "model_provider = 'openai'`nmodel = 'native-test'`nmodel_reasoning_effort = 'high'`n[mcp_servers.extra]`ncommand = 'keep'")
        (Invoke-CodexMode GPT).State | Should -Be 'SwitchCommitted'
        [IO.File]::ReadAllText($script:Config) | Should -Match "model = 'native-test'"
        (Invoke-CodexMode DeepSeek).State | Should -Be 'SwitchCommitted'
        [IO.File]::ReadAllText($script:Config) | Should -Match 'model = "custom-test"'
        (Invoke-CodexMode GPT).State | Should -Be 'SwitchCommitted'
        $text = [IO.File]::ReadAllText($script:Config)
        $text | Should -Match "model = 'native-test'"
        $text | Should -Match "model_reasoning_effort = 'high'"
        $text | Should -Match '\[mcp_servers.extra\]'
        $before = $text
        [void](Invoke-CodexMode GPT)
        [IO.File]::ReadAllText($script:Config) | Should -BeExactly $before
    }
    It 'blocks Launch when Desktop is not installed before writing' {
        Mock Get-DesktopIdentity -ModuleName CodexMode {
            [pscustomobject]@{ State = 'NotInstalled'; Reliable = $true; Kind = $null; ActivationMethod = $null }
        }
        Mock Get-DesktopState -ModuleName CodexMode { [pscustomobject]@{ State = 'NotInstalled'; Reliable = $true } }
        (Invoke-CodexMode GPT -Launch -TasksStopped -NonInteractive).Code | Should -Be 'DesktopNotInstalled'
        Test-Path (Join-Path $env:CODEX_HOME 'mode-switcher') | Should -BeFalse
    }
    It 'blocks non-interactive switching while Desktop runs even with task attestation' {
        Mock Get-DesktopState -ModuleName CodexMode { [pscustomobject]@{ State = 'Running'; Reliable = $true } }
        (Invoke-CodexMode GPT -Launch -WaitForExit -TasksStopped -NonInteractive).Code | Should -Be 'DesktopRunning'
        [IO.File]::ReadAllText($script:Config) | Should -BeExactly $script:Fixture
        Should -Invoke Request-DesktopActivation -ModuleName CodexMode -Times 0
    }
    It 'blocks configuration-only mutations when Desktop is running' {
        Mock Get-DesktopState -ModuleName CodexMode { [pscustomobject]@{ State = 'Running'; Reliable = $true } }
        (Invoke-CodexMode GPT -NonInteractive).Code | Should -Be 'DesktopRunning'
        Test-Path (Join-Path $env:CODEX_HOME 'mode-switcher') | Should -BeFalse
    }
    It 'blocks an unreliable application identity' {
        Mock Get-DesktopIdentity -ModuleName CodexMode {
            [pscustomobject]@{ State = 'Unknown'; Reliable = $false; Kind = $null; ActivationMethod = $null }
        }
        Mock Get-DesktopState -ModuleName CodexMode { [pscustomobject]@{ State = 'Unknown'; Reliable = $false } }
        (Invoke-CodexMode GPT -NonInteractive).Code | Should -Be 'DesktopUnknown'
        Test-Path (Join-Path $env:CODEX_HOME 'mode-switcher') | Should -BeFalse
    }
    It 'does not treat absence of a process as task-completion attestation' {
        (Invoke-CodexMode GPT -Launch -NonInteractive).Code | Should -Be 'TaskConfirmationRequired'
        Test-Path (Join-Path $env:CODEX_HOME 'mode-switcher') | Should -BeFalse
    }
    It 'honors cancellation before creating files' {
        Mock Confirm-DesktopTasksStopped -ModuleName CodexMode { $false }
        (Invoke-CodexMode GPT -Launch).Code | Should -Be 'Cancelled'
        Test-Path (Join-Path $env:CODEX_HOME 'mode-switcher') | Should -BeFalse
    }
    It 'waits only after confirmation and proceeds after observed normal exit' {
        $script:Exited = $false
        Mock Get-DesktopState -ModuleName CodexMode {
            [pscustomobject]@{ State = if ($script:Exited) { 'Ready' } else { 'Running' }; Reliable = $true }
        }
        Mock Wait-DesktopExit -ModuleName CodexMode { $script:Exited = $true; [pscustomobject]@{ State = 'Ready'; Reliable = $true } }
        $result = Invoke-CodexMode GPT -WaitForExit
        $result.State | Should -Be 'SwitchCommitted'
        $result.Stages | Should -Contain 'WaitingForExit'
        Should -Invoke Confirm-DesktopTasksStopped -ModuleName CodexMode -Times 1
    }
    It 'bounds the wait for a Desktop that does not exit' {
        Mock Get-DesktopState -ModuleName CodexMode { [pscustomobject]@{ State = 'Running'; Reliable = $true } }
        $result = Invoke-CodexMode GPT -WaitForExit -ExitTimeoutSeconds 1
        $result.Code | Should -Be 'ExitTimeout'
        Test-Path (Join-Path $env:CODEX_HOME 'mode-switcher') | Should -BeFalse
    }
    It 'creates GPT config in an empty home' {
        Remove-Item -LiteralPath $script:Config
        (Invoke-CodexMode GPT -NonInteractive).Committed | Should -BeTrue
        [IO.File]::ReadAllText($script:Config) | Should -Match 'model_provider = "openai"'
    }
    It 'rejects a corrupt saved custom state without exposing its contents' {
        [void](Invoke-CodexMode GPT)
        $path = Join-Path $env:CODEX_HOME 'mode-switcher/deepseek-state.json'
        [IO.File]::WriteAllText($path, '{"private": "SYNTHETIC_PRIVATE_VALUE"')
        $result = Invoke-CodexMode DeepSeek
        $result.Code | Should -Be 'StateInvalid'
        ($result | ConvertTo-Json -Depth 8) | Should -Not -Match 'SYNTHETIC_PRIVATE_VALUE'
    }
    It 'rolls back newly written provider state when config write fails' {
        Mock Write-AtomicFile -ModuleName CodexMode -ParameterFilter { $Path.EndsWith('config.toml') } { throw 'Synthetic write failure' }
        $result = Invoke-CodexMode GPT
        $result.State | Should -Be 'Failed'
        $result.Committed | Should -BeFalse
        $result.Rollback | Should -Be 'Restored'
        [IO.File]::ReadAllText($script:Config) | Should -BeExactly $script:Fixture
        Test-Path (Join-Path $env:CODEX_HOME 'mode-switcher/deepseek-state.json') | Should -BeFalse
    }
    It 'restores the previous state bytes on pre-commit failure' {
        [void](Invoke-CodexMode Init)
        $statePath = Join-Path $env:CODEX_HOME 'mode-switcher/deepseek-state.json'
        $before = [IO.File]::ReadAllText($statePath)
        Mock Write-AtomicFile -ModuleName CodexMode -ParameterFilter { $Path.EndsWith('config.toml') } { throw 'Synthetic write failure' }
        (Invoke-CodexMode GPT).Rollback | Should -Be 'Restored'
        [IO.File]::ReadAllText($statePath) | Should -BeExactly $before
    }
    It 'detects config changes while waiting/discovering before mutation' {
        Mock Get-DesktopState -ModuleName CodexMode {
            [IO.File]::WriteAllText((Join-Path $env:CODEX_HOME 'config.toml'), '# external edit')
            [pscustomobject]@{ State = 'Ready'; Reliable = $true }
        }
        (Invoke-CodexMode GPT).Code | Should -Be 'ConcurrentChange'
        [IO.File]::ReadAllText($script:Config) | Should -BeExactly '# external edit'
        Test-Path (Join-Path $env:CODEX_HOME 'mode-switcher/deepseek-state.json') | Should -BeFalse
    }
    It 'does not overwrite a concurrent writer during rollback' {
        Mock Write-TransactionJournal -ModuleName CodexMode -ParameterFilter { $Journal.status -eq 'Committed' } {
            [IO.File]::WriteAllText((Join-Path $env:CODEX_HOME 'config.toml'), '# concurrent edit after apply')
            throw 'Synthetic commit failure'
        }
        $result = Invoke-CodexMode GPT
        $result.Rollback | Should -Be 'Conflict'
        [IO.File]::ReadAllText($script:Config) | Should -BeExactly '# concurrent edit after apply'
        (Invoke-CodexMode Diagnose).Diagnostics.RecoveryStatus | Should -Be 'Required'
        (Invoke-CodexMode GPT).Code | Should -Be 'RecoveryRequired'
    }
    It 'reports activation failure separately and retains the committed config' {
        Mock Request-DesktopActivation -ModuleName CodexMode { throw 'Synthetic activation failure' }
        $result = Invoke-CodexMode GPT -Launch -TasksStopped -NonInteractive
        $result.State | Should -Be 'Failed'
        $result.Committed | Should -BeTrue
        $result.Rollback | Should -Be 'NotRequired'
        [IO.File]::ReadAllText($script:Config) | Should -Match 'model_provider = "openai"'
    }
    It 'does not roll back external edits when activation fails' {
        Mock Request-DesktopActivation -ModuleName CodexMode {
            [IO.File]::WriteAllText((Join-Path $env:CODEX_HOME 'config.toml'), '# changed by external app')
            throw 'Synthetic activation failure'
        }
        $result = Invoke-CodexMode GPT -Launch -TasksStopped -NonInteractive
        $result.Committed | Should -BeTrue
        [IO.File]::ReadAllText($script:Config) | Should -BeExactly '# changed by external app'
    }
    It 'blocks activation when configuration changes after commit' {
        Mock Get-DesktopState -ModuleName CodexMode {
            $journals = @(Get-ChildItem (Join-Path $env:CODEX_HOME 'mode-switcher/transactions') -Filter '*.json' -ErrorAction SilentlyContinue)
            foreach ($file in $journals) {
                if ((Get-Content $file.FullName -Raw | ConvertFrom-Json).status -eq 'Committed') {
                    [IO.File]::WriteAllText((Join-Path $env:CODEX_HOME 'config.toml'), '# newer external selection')
                }
            }
            [pscustomobject]@{ State = 'Ready'; Reliable = $true }
        }
        $result = Invoke-CodexMode GPT -Launch -TasksStopped -NonInteractive
        $result.Code | Should -Be 'ConcurrentChange'
        $result.Committed | Should -BeTrue
        $result.LaunchRequested | Should -BeFalse
        [IO.File]::ReadAllText($script:Config) | Should -BeExactly '# newer external selection'
        Should -Invoke Request-DesktopActivation -ModuleName CodexMode -Times 0
    }
    It 'does not call an activation acknowledgement verified launch' {
        Mock Request-DesktopActivation -ModuleName CodexMode { 777 }
        $result = Invoke-CodexMode GPT -Launch -TasksStopped -LaunchTimeoutSeconds 1 -NonInteractive
        $result.Code | Should -Be 'LaunchTimeout'
        $result.Committed | Should -BeTrue
        $result.LaunchVerified | Should -BeFalse
    }
    It 'DryRun creates no state, backup, lock or launcher side effects' {
        $before = @(Get-ChildItem -LiteralPath $env:CODEX_HOME -Recurse -Force | ForEach-Object FullName)
        $result = Invoke-CodexMode GPT -Launch -DryRun -TasksStopped -NonInteractive
        $result.DryRun | Should -BeTrue
        $result.Plan.WriteRoles | Should -Contain 'config'
        (@(Get-ChildItem -LiteralPath $env:CODEX_HOME -Recurse -Force | ForEach-Object FullName) -join '|') | Should -BeExactly ($before -join '|')
        [IO.File]::ReadAllText($script:Config) | Should -BeExactly $script:Fixture
        Should -Invoke Request-DesktopActivation -ModuleName CodexMode -Times 0
        Should -Invoke Confirm-DesktopTasksStopped -ModuleName CodexMode -Times 0
    }
    It 'DryRun remains side effect free when the entire home is absent' {
        $env:CODEX_HOME = Join-Path $TestDrive 'absent-home'
        (Invoke-CodexMode GPT -DryRun).Code | Should -Be 'Preview'
        Test-Path $env:CODEX_HOME | Should -BeFalse
    }
    It 'keeps embedded provider credentials out of status, plans and transaction journals' {
        $text = $script:Fixture.Replace('name = "Synthetic provider"', 'name = "Synthetic provider"' + "`nexperimental_bearer_token = 'SYNTHETIC_PRIVATE_VALUE'")
        [IO.File]::WriteAllText($script:Config, $text)
        $result = Invoke-CodexMode GPT
        $result.Committed | Should -BeTrue
        $journal = Get-Content (Join-Path $env:CODEX_HOME "mode-switcher/transactions/$($result.TransactionId).json") -Raw
        (($result | ConvertTo-Json -Depth 8) + $journal) | Should -Not -Match 'SYNTHETIC_PRIVATE_VALUE'
    }
    It 'redacts suspicious model labels in diagnostics' {
        [IO.File]::WriteAllText($script:Config, 'model = "synthetic-secret-value"')
        (Invoke-CodexMode Status).Diagnostics.Model | Should -Be '(redacted)'
    }
    It 'blocks Desktop launch with an active profile override' {
        [IO.File]::WriteAllText($script:Config, "profile = 'other'`n" + $script:Fixture)
        (Invoke-CodexMode GPT -Launch -TasksStopped).Code | Should -Be 'OverrideConflict'
    }
    It 'blocks quoted root profile overrides as well' {
        [IO.File]::WriteAllText($script:Config, "'profile' = 'other'`n" + $script:Fixture)
        (Invoke-CodexMode GPT -Launch -TasksStopped).Code | Should -Be 'OverrideConflict'
        Test-Path (Join-Path $env:CODEX_HOME 'mode-switcher') | Should -BeFalse
    }
    It 'uses conservative MSIX home binding for custom CODEX_HOME' {
        Mock Get-DesktopIdentity -ModuleName CodexMode {
            [pscustomobject]@{ State = 'Installed'; Reliable = $true; Kind = 'Msix'; ActivationMethod = 'IApplicationActivationManager' }
        }
        (Invoke-CodexMode GPT -Launch -TasksStopped).Code | Should -Be 'DesktopHomeUnverified'
        Test-Path (Join-Path $env:CODEX_HOME 'mode-switcher') | Should -BeFalse
    }
    It 'refuses launch flags on non-switching commands' {
        (Invoke-CodexMode Init -Launch).Code | Should -Be 'ArgumentsInvalid'
    }
    It 'recovers a prepared transaction from validated backups' {
        $first = Invoke-CodexMode GPT
        $journalPath = Join-Path $env:CODEX_HOME "mode-switcher/transactions/$($first.TransactionId).json"
        $journal = Get-Content -LiteralPath $journalPath -Raw | ConvertFrom-Json
        $journal.status = 'Prepared' # Simulated process loss before commit acknowledgement.
        [IO.File]::WriteAllText($journalPath, ($journal | ConvertTo-Json -Depth 8))
        $result = Invoke-CodexMode Recover -TransactionId $first.TransactionId -NonInteractive
        $result.Code | Should -Be 'Recovered'
        $result.Rollback | Should -Be 'Restored'
        [IO.File]::ReadAllText($script:Config) | Should -BeExactly $script:Fixture
        Test-Path (Join-Path $env:CODEX_HOME 'mode-switcher/deepseek-state.json') | Should -BeFalse
        (Invoke-CodexMode Diagnose).Diagnostics.RecoveryStatus | Should -Be 'Clear'
    }
    It 'refuses recovery across a committed transaction boundary' {
        $first = Invoke-CodexMode GPT
        (Invoke-CodexMode Recover -TransactionId $first.TransactionId).Code | Should -Be 'RecoveryInvalid'
        [IO.File]::ReadAllText($script:Config) | Should -Match 'model_provider = "openai"'
    }
    It 'refuses traversal in recovery transaction IDs' {
        (Invoke-CodexMode Recover -TransactionId '../private').Code | Should -Be 'RecoveryInvalid'
    }
    It 'rejects a tampered recovery backup before restoring anything' {
        $first = Invoke-CodexMode GPT
        $journalPath = Join-Path $env:CODEX_HOME "mode-switcher/transactions/$($first.TransactionId).json"
        $journal = Get-Content -LiteralPath $journalPath -Raw | ConvertFrom-Json
        $journal.status = 'Prepared'
        [IO.File]::WriteAllText($journalPath, ($journal | ConvertTo-Json -Depth 8))
        [IO.File]::WriteAllText((Join-Path $env:CODEX_HOME "mode-switcher/backups/config.$($first.TransactionId).toml"), '# tampered')
        (Invoke-CodexMode Recover -TransactionId $first.TransactionId).Code | Should -Be 'RecoveryInvalid'
        [IO.File]::ReadAllText($script:Config) | Should -Match 'model_provider = "openai"'
    }
    It 'does not remove case-distinct unrelated TOML keys' {
        [IO.File]::WriteAllText($script:Config, "MODEL = 'case-sensitive-unrelated'`n" + $script:Fixture)
        (Invoke-CodexMode GPT).Committed | Should -BeTrue
        [IO.File]::ReadAllText($script:Config) | Should -Match "MODEL = 'case-sensitive-unrelated'"
    }
    It 'retries a transient Unknown identity and keeps the activation PID' {
        $script:Phase = 'before'
        $script:Unknowns = 0
        Mock Get-DesktopState -ModuleName CodexMode {
            if ($script:Phase -eq 'before') {
                return [pscustomobject]@{ State = 'Ready'; Reliable = $true; ProcessIds = @(); TaskActivity = 'Unknown' }
            }
            $script:Unknowns++
            if ($script:Unknowns -lt 3) {
                return [pscustomobject]@{ State = 'Unknown'; Reliable = $false; ProcessIds = @(); TaskActivity = 'Unknown' }
            }
            return [pscustomobject]@{ State = 'Running'; Reliable = $true; ProcessIds = @(4242); TaskActivity = 'Unknown' }
        }
        Mock Request-DesktopActivation -ModuleName CodexMode { $script:Phase = 'after'; return 4242 }
        $result = Invoke-CodexMode GPT -Launch -TasksStopped -NonInteractive
        $result.Code | Should -Be 'LaunchVerified'
        $result.ActivationAccepted | Should -BeTrue
        $result.ActivationProcessId | Should -Be 4242
        $result.ProcessVerification | Should -Be 'Verified'
        $result.ProviderLoaded | Should -Be 'NotVerified'
        $script:Unknowns | Should -BeGreaterThan 1
    }
    It 'accepts Ready then Unknown then Running without LaunchUnknown' {
        $script:Phase = 'before'
        $script:Observations = @('Unknown', 'Unknown', 'Running')
        Mock Get-DesktopState -ModuleName CodexMode {
            if ($script:Phase -eq 'before') {
                return [pscustomobject]@{ State = 'Ready'; Reliable = $true; ProcessIds = @(); TaskActivity = 'Unknown' }
            }
            $next = $script:Observations[0]
            if ($script:Observations.Count -gt 1) { $script:Observations = @($script:Observations | Select-Object -Skip 1) }
            return [pscustomobject]@{ State = $next; Reliable = ($next -ne 'Unknown'); ProcessIds = @(if ($next -eq 'Running') { 5150 }); TaskActivity = 'Unknown' }
        }
        Mock Request-DesktopActivation -ModuleName CodexMode { $script:Phase = 'after'; return 5150 }
        (Invoke-CodexMode GPT -Launch -TasksStopped -NonInteractive).Code | Should -Be 'LaunchVerified'
    }
    It 'fails closed when identity stays Unknown for the whole timeout' {
        $script:Phase = 'before'
        Mock Get-DesktopState -ModuleName CodexMode {
            $state = if ($script:Phase -eq 'before') { 'Ready' } else { 'Unknown' }
            [pscustomobject]@{ State = $state; Reliable = ($state -ne 'Unknown'); ProcessIds = @(); TaskActivity = 'Unknown' }
        }
        Mock Request-DesktopActivation -ModuleName CodexMode { $script:Phase = 'after'; return 6161 }
        $result = Invoke-CodexMode GPT -Launch -TasksStopped -NonInteractive -LaunchTimeoutSeconds 1
        $result.Code | Should -Be 'LaunchUnknown'
        $result.Committed | Should -BeTrue
        $result.Rollback | Should -Be 'NotRequired'
        $result.ActivationAccepted | Should -BeTrue
        $result.ActivationProcessId | Should -Be 6161
        $result.ProcessVerification | Should -Be 'Unverified'
        $result.LaunchVerified | Should -BeFalse
        [IO.File]::ReadAllText($script:Config) | Should -Match 'model_provider = "openai"'
        $result.Diagnostics.Provider | Should -Be 'openai'
    }
    It 'treats an exited activation PID as a handoff and still verifies the replacement' {
        $script:Phase = 'before'
        $script:Polls = 0
        Mock Get-ActivationProcessEvidence -ModuleName CodexMode {
            [pscustomobject]@{ State = 'Exited'; Reliable = $true; Reason = 'ActivationPidExited'; ProcessId = 7171 }
        }
        Mock Get-DesktopState -ModuleName CodexMode {
            if ($script:Phase -eq 'before') {
                return [pscustomobject]@{ State = 'Ready'; Reliable = $true; ProcessIds = @(); TaskActivity = 'Unknown' }
            }
            $script:Polls++
            $state = if ($script:Polls -lt 2) { 'Ready' } else { 'Running' }
            [pscustomobject]@{ State = $state; Reliable = $true; ProcessIds = @(if ($state -eq 'Running') { 8181 }); TaskActivity = 'Unknown' }
        }
        Mock Request-DesktopActivation -ModuleName CodexMode { $script:Phase = 'after'; return 7171 }
        $result = Invoke-CodexMode GPT -Launch -TasksStopped -NonInteractive
        $result.Code | Should -Be 'LaunchVerified'
        $result.ActivationProcessId | Should -Be 7171
        $result.ProcessVerification | Should -Be 'Verified'
    }
    It 'does not trust an activation PID whose executable identity does not match' {
        $script:Phase = 'before'
        Mock Get-ActivationProcessEvidence -ModuleName CodexMode {
            [pscustomobject]@{ State = 'Mismatch'; Reliable = $true; Reason = 'ActivationPidIdentityMismatch'; ProcessId = 9191 }
        }
        Mock Get-DesktopState -ModuleName CodexMode {
            [pscustomobject]@{ State = 'Ready'; Reliable = $true; ProcessIds = @(); TaskActivity = 'Unknown' }
        }
        Mock Request-DesktopActivation -ModuleName CodexMode { $script:Phase = 'after'; return 9191 }
        $result = Invoke-CodexMode GPT -Launch -TasksStopped -NonInteractive -LaunchTimeoutSeconds 1
        $result.Code | Should -Be 'LaunchIdentityMismatch'
        $result.Committed | Should -BeTrue
        $result.Rollback | Should -Be 'NotRequired'
        $result.ProcessVerification | Should -Be 'Mismatch'
        $result.LaunchVerified | Should -BeFalse
        [IO.File]::ReadAllText($script:Config) | Should -Match 'model_provider = "openai"'
    }
    It 'verifies a matched activation PID even while the broad snapshot is Unknown' {
        $script:Phase = 'before'
        Mock Get-DesktopState -ModuleName CodexMode {
            $state = if ($script:Phase -eq 'before') { 'Ready' } else { 'Unknown' }
            [pscustomobject]@{ State = $state; Reliable = ($state -eq 'Ready'); ProcessIds = @(); TaskActivity = 'Unknown' }
        }
        Mock Get-ActivationProcessEvidence -ModuleName CodexMode {
            if ($script:Phase -eq 'before') {
                return [pscustomobject]@{ State = 'Absent'; Reliable = $false; Reason = 'NoActivationPid'; ProcessId = 0 }
            }
            [pscustomobject]@{ State = 'Matched'; Reliable = $true; Reason = 'ActivationPidIdentityMatched'; ProcessId = 1010 }
        }
        Mock Request-DesktopActivation -ModuleName CodexMode { $script:Phase = 'after'; return 1010 }
        $result = Invoke-CodexMode GPT -Launch -TasksStopped -NonInteractive
        $result.Code | Should -Be 'LaunchVerified'
        $result.ActivationProcessId | Should -Be 1010
        $result.Diagnostics.Provider | Should -Be 'openai'
        $result.Diagnostics.Model | Should -Not -Be 'custom-test'
    }
}

Describe 'Explicit profile shortcuts' {
    BeforeEach { $script:ProfilePath = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '/profile.ps1') }
    It 'previews install without creating a profile directory' {
        $result = Invoke-DesktopShortcut -ProfilePath $script:ProfilePath -DryRun
        $result.Preview | Should -Match 'GPT -Launch'
        Test-Path (Split-Path $script:ProfilePath) | Should -BeFalse
    }
    It 'installs idempotently and uninstalls without removing unrelated functions' {
        [IO.Directory]::CreateDirectory((Split-Path $script:ProfilePath)) | Out-Null
        [IO.File]::WriteAllText($script:ProfilePath, 'function existing-command { "keep" }')
        $install = Invoke-DesktopShortcut -ProfilePath $script:ProfilePath
        Test-Path $install.BackupPath | Should -BeTrue
        (Invoke-DesktopShortcut -ProfilePath $script:ProfilePath).Changed | Should -BeFalse
        [void](Invoke-DesktopShortcut -Action Uninstall -ProfilePath $script:ProfilePath)
        $text = [IO.File]::ReadAllText($script:ProfilePath)
        $text | Should -Match 'function existing-command'
        $text | Should -Not -Match 'function global:cdx'
    }
    It 'refuses existing user shortcut functions' {
        [IO.Directory]::CreateDirectory((Split-Path $script:ProfilePath)) | Out-Null
        $original = 'function cdx-gpt { "mine" }'
        [IO.File]::WriteAllText($script:ProfilePath, $original)
        { Invoke-DesktopShortcut -ProfilePath $script:ProfilePath } | Should -Throw '*conflict*'
        [IO.File]::ReadAllText($script:ProfilePath) | Should -BeExactly $original
    }
    It 'refuses edited owned blocks instead of overwriting user changes' {
        [void](Invoke-DesktopShortcut -ProfilePath $script:ProfilePath)
        $edited = [IO.File]::ReadAllText($script:ProfilePath).Replace('GPT -Launch', 'GPT -Launch -TasksStopped')
        [IO.File]::WriteAllText($script:ProfilePath, $edited)
        { Invoke-DesktopShortcut -Action Uninstall -ProfilePath $script:ProfilePath } | Should -Throw '*edited*'
        [IO.File]::ReadAllText($script:ProfilePath) | Should -BeExactly $edited
    }
}
