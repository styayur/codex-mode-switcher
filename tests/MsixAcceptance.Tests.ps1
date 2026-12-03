BeforeAll {
    . (Join-Path (Split-Path $PSScriptRoot) 'scripts/Test-CodexModeSwitcher-MSIX.ps1')
    $script:AcceptanceModulePath = Join-Path (Split-Path $PSScriptRoot) 'src/CodexMode.psm1'
}

Describe 'MSIX acceptance isolation gates' {
    BeforeEach {
        $script:Context = [pscustomobject]@{
            MachineId = 'a' * 64
            UserSid = 'S-1-5-21-1-2-3-2002'
            SessionId = 2
            DefaultHome = 'C:\Users\SyntheticTest\.codex'
            ProfileMatches = $true
            Interactive = $true
            HomeEnvironment = @{ Process = ''; User = ''; Machine = '' }
        }
        $script:Isolation = @{
            SchemaVersion = 1
            Protected = @{ MachineId = 'a' * 64; UserSid = 'S-1-5-21-1-2-3-1001'; SessionId = 1 }
            Target = @{ MachineId = 'a' * 64; UserSid = 'S-1-5-21-1-2-3-2002'; SessionId = 2 }
        }
    }

    It 'accepts a distinct user and session on the configured machine' {
        @(Get-MsixIsolationBlocker $script:Context $script:Isolation).Count | Should -Be 0
    }
    It 'rejects the protected user even in another session' {
        $script:Context.UserSid = $script:Isolation.Protected.UserSid
        @(Get-MsixIsolationBlocker $script:Context $script:Isolation) | Should -Contain 'ProtectedHostIdentity'
    }
    It 'rejects a different user sharing the protected session' {
        $script:Context.SessionId = 1
        @(Get-MsixIsolationBlocker $script:Context $script:Isolation) | Should -Contain 'ProtectedHostIdentity'
    }
    It 'accepts a configured independent machine with the same session number' {
        $script:Context.MachineId = 'b' * 64
        $script:Context.SessionId = 1
        $script:Isolation.Target.MachineId = 'b' * 64
        $script:Isolation.Target.SessionId = 1
        @(Get-MsixIsolationBlocker $script:Context $script:Isolation).Count | Should -Be 0
    }
    It 'rejects an unexpected machine' {
        $script:Context.MachineId = 'c' * 64
        @(Get-MsixIsolationBlocker $script:Context $script:Isolation) | Should -Contain 'TargetIdentityMismatch'
    }
    It 'rejects a profile that differs from the user registry identity' {
        $script:Context.ProfileMatches = $false
        @(Get-MsixIsolationBlocker $script:Context $script:Isolation) | Should -Contain 'ProfileIdentityMismatch'
    }
    It 'rejects a missing isolation configuration' {
        @(Get-MsixIsolationBlocker $script:Context $null) | Should -Contain 'IsolationConfigRequired'
    }
    It 'rejects session zero' {
        $script:Isolation.Target.SessionId = 0
        @(Get-MsixIsolationBlocker $script:Context $script:Isolation) | Should -Contain 'InvalidTargetBinding'
    }
    It 'rejects a noninteractive caller' {
        $script:Context.Interactive = $false
        @(Get-MsixIsolationBlocker $script:Context $script:Isolation) | Should -Contain 'InteractiveSessionRequired'
    }
    It 'rejects custom CODEX_HOME at <Scope> scope' -ForEach @(
        @{ Scope = 'Process' }, @{ Scope = 'User' }, @{ Scope = 'Machine' }
    ) {
        $script:Context.HomeEnvironment[$Scope] = 'C:\SyntheticAlternateHome'
        @(Get-MsixIsolationBlocker $script:Context $script:Isolation) | Should -Contain ('CustomHome' + $Scope)
    }
    It 'writes a blocked report before calling the candidate for an unsafe Run' {
        Mock Get-MsixAcceptanceContext { $script:Context }
        Mock Invoke-MsixCandidate { throw 'Unexpected candidate call' }
        $script:Context.SessionId = 1
        $isolationFile = Join-Path $TestDrive 'isolation.json'
        $script:Isolation | ConvertTo-Json -Depth 4 | Set-Content $isolationFile
        $output = Join-Path $TestDrive 'blocked.json'
        $result = Invoke-MsixAcceptance -Run -IsolationConfigPath $isolationFile -OutputPath $output
        $result.Result | Should -Be 'Blocked'
        $result.EndToEnd | Should -Be 'NotRun'
        $result.ReleaseEligible | Should -BeFalse
        $result.RestoreStatus | Should -Be 'NotRequired'
        $result.Blockers | Should -Contain 'ProtectedHostIdentity'
        (Get-Content $output -Raw | ConvertFrom-Json).Result | Should -Be 'Blocked'
        Should -Invoke Invoke-MsixCandidate -Times 0
    }
    It 'writes sanitized evidence for an exception before preflight' {
        Mock Get-MsixAcceptanceContext { throw 'synthetic-private-value-must-be-absent' }
        $output = Join-Path $TestDrive 'early-failure.json'
        $result = Invoke-MsixAcceptance -OutputPath $output
        $result.EndToEnd | Should -Be 'NotRun'
        $result.Blockers | Should -Contain 'AcceptanceOperationFailed'
        Get-Content $output -Raw | Should -Not -Match 'synthetic-private-value'
    }
    It 'preserves an existing report' {
        $output = Join-Path $TestDrive 'existing.json'
        Set-Content $output 'existing evidence'
        { Invoke-MsixAcceptance -OutputPath $output } | Should -Throw
        (Get-Content $output -Raw).Trim() | Should -Be 'existing evidence'
    }
    It 'refuses evidence inside the candidate before creating a file' {
        Mock Get-MsixAcceptanceContext { throw 'Context must not be read' }
        $checkout = Join-Path $TestDrive 'candidate'
        [void][IO.Directory]::CreateDirectory($checkout)
        $output = Join-Path $checkout 'report.json'
        { Invoke-MsixAcceptance -Checkout $checkout -OutputPath $output } | Should -Throw '*outside the candidate*'
        Test-Path $output | Should -BeFalse
        Should -Invoke Get-MsixAcceptanceContext -Times 0
    }
    It 'applies the protected-session gate to restoration as well as activation' {
        Mock Get-MsixAcceptanceContext { $script:Context }
        Mock Invoke-MsixCandidate { throw 'Unexpected candidate call' }
        $script:Context.SessionId = 1
        $isolationFile = Join-Path $TestDrive 'restore-isolation.json'
        $script:Isolation | ConvertTo-Json -Depth 4 | Set-Content $isolationFile
        $result = Invoke-MsixAcceptance -RestoreRunId ('a' * 32) -IsolationConfigPath $isolationFile -OutputPath (Join-Path $TestDrive 'restore-blocked.json')
        $result.Result | Should -Be 'Blocked'
        $result.Blockers | Should -Contain 'ProtectedHostIdentity'
        $result.MsixAcceptanceComplete | Should -BeFalse
        Should -Invoke Invoke-MsixCandidate -Times 0
    }
    It 'rejects an activation probe in the protected session before loading the candidate' {
        Mock Get-MsixAcceptanceContext { $script:Context }
        Mock Invoke-MsixCandidate { throw 'Unexpected candidate call' }
        Mock Invoke-MsixPackageActivation { throw 'Unexpected activation' }
        $script:Context.SessionId = 1
        $isolationFile = Join-Path $TestDrive 'probe-isolation.json'
        $script:Isolation | ConvertTo-Json -Depth 4 | Set-Content $isolationFile
        $result = Invoke-MsixAcceptance -ProbeActivation -IsolationConfigPath $isolationFile -OutputPath (Join-Path $TestDrive 'probe-blocked.json')
        $result.Blockers | Should -Contain 'ProtectedHostIdentity'
        $result.EndToEnd | Should -Be 'NotRun'
        Should -Invoke Invoke-MsixCandidate -Times 0
        Should -Invoke Invoke-MsixPackageActivation -Times 0
    }
    It 'rejects conflicting activation and round-trip actions' {
        Mock Get-MsixAcceptanceContext { throw 'Context must not be read' }
        $result = Invoke-MsixAcceptance -Run -ProbeActivation -OutputPath (Join-Path $TestDrive 'conflicting.json')
        $result.Blockers | Should -Contain 'ConflictingActions'
        Should -Invoke Get-MsixAcceptanceContext -Times 0
    }
}

Describe 'MSIX activation-only reports with synthetic launch evidence' {
    BeforeEach {
        $script:ProbeReport = @{
            Steps = [Collections.Generic.List[object]]::new()
            Result = 'Blocked'; EndToEnd = 'NotRun'; MsixAcceptanceComplete = $false
        }
        $script:ProbeIdentity = @{ Aumid = 'Synthetic!App' }
        $script:ProbeDiagnostic = @{ Diagnostics = @{
            Provider = 'openai'; Model = ''; DesktopState = 'Ready'; DesktopStateReliable = $true
        }}
        Mock Assert-MsixClosed {}
        Mock Invoke-MsixPackageActivation { @{ ActivationProcessId = 12345; ProcessVerification = 'Verified' } }
        Mock Test-MsixProcessIsolation { $true }
    }
    It 'records activation independently of provider round-trip acceptance' {
        Invoke-MsixActivationProbe $null @{} $script:ProbeReport $script:ProbeIdentity $script:ProbeDiagnostic
        $script:ProbeReport.Result | Should -Be 'ActivationVerified'
        $script:ProbeReport.EndToEnd | Should -Be 'NotRun'
        $script:ProbeReport.MsixAcceptanceComplete | Should -BeFalse
        $script:ProbeReport.Steps[0].Committed | Should -BeFalse
        $script:ProbeReport.Steps[0].ProviderLoaded | Should -Be 'NotVerified'
        $script:ProbeReport.Steps[0].ActivationProcessId | Should -Be 12345
    }
    It 'refuses a process whose independent identity cannot be verified' {
        Mock Test-MsixProcessIsolation { $false }
        { Invoke-MsixActivationProbe $null @{} $script:ProbeReport $script:ProbeIdentity $script:ProbeDiagnostic } |
            Should -Throw '*IndependentProcessNotVerified*'
        $script:ProbeReport.Result | Should -Be 'Blocked'
        $script:ProbeReport.EndToEnd | Should -Be 'NotRun'
    }
}

Describe 'MSIX activation process isolation evidence with synthetic inventory' {
    BeforeEach {
        $script:ProcessContext = [pscustomobject]@{ SessionId = 2; UserSid = 'S-1-5-21-1-2-3-2002' }
        $script:ProcessIdentity = [pscustomobject]@{ ExecutablePath = 'C:\synthetic\Desktop.exe' }
        $script:Started = [datetime]::UtcNow
        $script:ProcessRecord = New-CimInstance -ClassName Win32_Process -ClientOnly -Property @{
            ProcessId = [uint32]12345
            SessionId = [uint32]2
            ExecutablePath = 'C:\synthetic\Desktop.exe'
            CreationDate = $script:Started
        }
        Mock Get-CimInstance { $script:ProcessRecord }
        Mock Invoke-CimMethod { [pscustomobject]@{ ReturnValue = 0; Sid = 'S-1-5-21-1-2-3-2002' } }
    }
    It 'requires a new process with the exact path and target owner' {
        Test-MsixProcessIsolation $script:ProcessContext $script:ProcessIdentity $script:Started | Should -BeTrue
    }
    It 'rejects a matching executable owned by the protected user' {
        Mock Invoke-CimMethod { [pscustomobject]@{ ReturnValue = 0; Sid = 'S-1-5-21-1-2-3-1001' } }
        Test-MsixProcessIsolation $script:ProcessContext $script:ProcessIdentity $script:Started | Should -BeFalse
    }
    It 'rejects a process from another session before reading its owner' {
        $script:ProcessRecord.SessionId = 1
        Test-MsixProcessIsolation $script:ProcessContext $script:ProcessIdentity $script:Started | Should -BeFalse
        Should -Invoke Invoke-CimMethod -Times 0
    }
    It 'rejects a same-name executable with a different path' {
        $script:ProcessRecord.ExecutablePath = 'C:\unrelated\Desktop.exe'
        Test-MsixProcessIsolation $script:ProcessContext $script:ProcessIdentity $script:Started | Should -BeFalse
    }
    It 'rejects a process that predates activation' {
        $script:ProcessRecord.CreationDate = $script:Started.AddMinutes(-5)
        Test-MsixProcessIsolation $script:ProcessContext $script:ProcessIdentity $script:Started | Should -BeFalse
    }
    It 'compares a local activation timestamp with the process timestamp in UTC' {
        Test-MsixProcessIsolation $script:ProcessContext $script:ProcessIdentity $script:Started.ToLocalTime() | Should -BeTrue
        $script:ProcessRecord.CreationDate = $script:Started.AddMinutes(-5)
        Test-MsixProcessIsolation $script:ProcessContext $script:ProcessIdentity $script:Started.ToLocalTime() | Should -BeFalse
    }
    It 'rejects an inaccessible owner' {
        Mock Invoke-CimMethod { [pscustomobject]@{ ReturnValue = 2; Sid = $null } }
        Test-MsixProcessIsolation $script:ProcessContext $script:ProcessIdentity $script:Started | Should -BeFalse
    }
}

Describe 'MSIX acceptance sanitized step evidence' {
    It 'records the activation PID and diagnostic labels without inferring provider use' {
        $report = @{ Steps = [Collections.Generic.List[object]]::new() }
        $result = [pscustomobject]@{
            State = 'LaunchVerified'
            Code = 'LaunchVerified'
            Committed = $true
            ActivationAccepted = $true
            ActivationProcessId = 12345
            LaunchVerified = $true
            ProcessVerification = 'Verified'
            ProviderLoaded = 'NotVerified'
            Message = 'synthetic-private-value-must-be-absent'
            Diagnostics = [pscustomobject]@{
                Provider = 'synthetic-provider'
                Model = 'synthetic-model'
                DesktopState = 'Running'
                DesktopStateReliable = $true
                PrivateValue = 'synthetic-private-value-must-be-absent'
            }
        }
        $step = Add-MsixStep $report 'DeepSeek' $result
        $step.ActivationProcessId | Should -Be 12345
        $step.ReportedProvider | Should -Be 'synthetic-provider'
        $step.ReportedModel | Should -Be 'synthetic-model'
        $step.ProviderLoaded | Should -Be 'NotVerified'
        $step.ProviderObservation | Should -Be 'NotAttempted'
        $step.IndependentProcessVerified | Should -BeFalse
        $report | ConvertTo-Json -Depth 6 | Should -Not -Match 'synthetic-private-value'
    }
}

Describe 'MSIX acceptance recovery on synthetic managed files' {
    BeforeEach {
        $script:OriginalAcceptanceHome = $env:CODEX_HOME
        $env:CODEX_HOME = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($env:CODEX_HOME)
        $script:Module = Import-Module $script:AcceptanceModulePath -PassThru -Force
        $script:RecoveryContext = [pscustomobject]@{
            MachineId = 'a' * 64
            UserSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            DefaultHome = $env:CODEX_HOME
        }
        $script:ConfigPath = Join-Path $env:CODEX_HOME 'config.toml'
        $script:OriginalBytes = [Text.Encoding]::UTF8.GetBytes("model_provider = 'openai'`r`nmodel = 'synthetic-native'`r`n")
        [IO.File]::WriteAllBytes($script:ConfigPath, $script:OriginalBytes)
        Mock Get-DesktopIdentity -ModuleName CodexMode {
            [pscustomobject]@{
                State = 'Installed'; Reliable = $true; Kind = 'Msix'; Aumid = 'Synthetic!App'
                ExecutablePath = 'C:\synthetic\Desktop.exe'; Version = '26.1029.7803.0'; ActivationMethod = 'Synthetic'
            }
        }
        Mock Get-DesktopState -ModuleName CodexMode {
            [pscustomobject]@{ State = 'Ready'; Reliable = $true; ProcessIds = @() }
        }
        Mock Request-DesktopActivation -ModuleName CodexMode { throw 'Real activation forbidden in regression tests' }
    }
    AfterEach {
        $env:CODEX_HOME = $script:OriginalAcceptanceHome
        Remove-Module $script:Module -ErrorAction SilentlyContinue
    }

    It 'restores original bytes and absent state after a real synthetic transaction' {
        $recovery = New-MsixReceipt $script:Module $script:RecoveryContext
        $result = Invoke-MsixMutation $script:Module $recovery @{ Mode = 'GPT'; NonInteractive = $true }
        $result.Committed | Should -BeTrue -Because $result.Code
        $recovery.Data.InFlight | Should -BeFalse
        Restore-MsixSelection $script:Module $recovery 'Synthetic!App' | Should -Be 'Restored'
        [Convert]::ToHexString([IO.File]::ReadAllBytes($script:ConfigPath)) | Should -Be ([Convert]::ToHexString($script:OriginalBytes))
        Test-Path (Join-Path $env:CODEX_HOME 'mode-switcher\gpt-state.json') | Should -BeFalse
        $loaded = Read-MsixReceipt $script:Module $script:RecoveryContext $recovery.Data.RunId
        $loaded.Data.RestoreStatus | Should -Be 'Restored'
        Restore-MsixSelection $script:Module $loaded 'Synthetic!App' | Should -Be 'Restored'
        Should -Invoke Request-DesktopActivation -ModuleName CodexMode -Times 0
    }
    It 'resumes after one managed file was restored before interruption' {
        $recovery = New-MsixReceipt $script:Module $script:RecoveryContext
        $result = Invoke-MsixMutation $script:Module $recovery @{ Mode = 'GPT'; NonInteractive = $true }
        $result.Committed | Should -BeTrue -Because $result.Code
        [IO.File]::WriteAllBytes($script:ConfigPath, $script:OriginalBytes)
        Restore-MsixSelection $script:Module $recovery 'Synthetic!App' | Should -Be 'Restored'
        Test-Path (Join-Path $env:CODEX_HOME 'mode-switcher\gpt-state.json') | Should -BeFalse
    }
    It 'keeps credential and session sentinels outside the private receipt' {
        [IO.File]::WriteAllText((Join-Path $env:CODEX_HOME 'auth.json'), 'synthetic-auth-sentinel')
        [IO.File]::WriteAllText((Join-Path $env:CODEX_HOME 'state.sqlite'), 'synthetic-state-sentinel')
        $recovery = New-MsixReceipt $script:Module $script:RecoveryContext
        (Get-Acl -LiteralPath $recovery.Directory).AreAccessRulesProtected | Should -BeTrue
        @($recovery.Data.Entries.role | Sort-Object) -join ',' | Should -Be 'config,gpt,state'
        $result = Invoke-MsixMutation $script:Module $recovery @{ Mode = 'GPT'; NonInteractive = $true }
        $result.Committed | Should -BeTrue -Because $result.Code
        Restore-MsixSelection $script:Module $recovery 'Synthetic!App' | Should -Be 'Restored'
        [IO.File]::ReadAllText((Join-Path $env:CODEX_HOME 'auth.json')) | Should -Be 'synthetic-auth-sentinel'
        [IO.File]::ReadAllText((Join-Path $env:CODEX_HOME 'state.sqlite')) | Should -Be 'synthetic-state-sentinel'
        (Get-ChildItem -LiteralPath $recovery.Directory -File | Get-Content -Raw) -join "`n" | Should -Not -Match 'synthetic-(auth|state)-sentinel'
    }
    It 'preserves a newer edit and requires recovery' {
        $recovery = New-MsixReceipt $script:Module $script:RecoveryContext
        (Invoke-MsixMutation $script:Module $recovery @{ Mode = 'GPT'; NonInteractive = $true }).Committed | Should -BeTrue
        [IO.File]::WriteAllText($script:ConfigPath, "model = 'external-synthetic-edit'")
        { Restore-MsixSelection $script:Module $recovery 'Synthetic!App' } | Should -Throw '*RestoreConflict*'
        [IO.File]::ReadAllText($script:ConfigPath) | Should -Be "model = 'external-synthetic-edit'"
    }
    It 'refuses a corrupted backup before restoring any file' {
        $recovery = New-MsixReceipt $script:Module $script:RecoveryContext
        (Invoke-MsixMutation $script:Module $recovery @{ Mode = 'GPT'; NonInteractive = $true }).Committed | Should -BeTrue
        $before = (Get-FileHash $script:ConfigPath).Hash
        [IO.File]::WriteAllText((Join-Path $recovery.Directory 'config.before'), 'corrupted synthetic backup')
        { Restore-MsixSelection $script:Module $recovery 'Synthetic!App' } | Should -Throw '*RestoreBackupInvalid*'
        (Get-FileHash $script:ConfigPath).Hash | Should -Be $before
    }
    It 'leaves files alone while the test desktop runs' {
        $recovery = New-MsixReceipt $script:Module $script:RecoveryContext
        Mock Get-DesktopState -ModuleName CodexMode {
            [pscustomobject]@{ State = 'Running'; Reliable = $true; ProcessIds = @() }
        }
        { Restore-MsixSelection $script:Module $recovery 'Synthetic!App' } | Should -Throw '*TestDesktopMustExitNormally*'
        [Convert]::ToHexString([IO.File]::ReadAllBytes($script:ConfigPath)) | Should -Be ([Convert]::ToHexString($script:OriginalBytes))
    }
    It 'refuses recovery of a mutation with an unrecorded outcome' {
        $recovery = New-MsixReceipt $script:Module $script:RecoveryContext
        $recovery.Data.InFlight = $true
        { Restore-MsixSelection $script:Module $recovery 'Synthetic!App' } | Should -Throw '*InterruptedMutationNeedsJournalReview*'
    }
    It 'rejects another test identity and traversal in restore identifiers' {
        $recovery = New-MsixReceipt $script:Module $script:RecoveryContext
        $script:RecoveryContext.UserSid = 'S-1-5-21-1-2-3-9999'
        { Read-MsixReceipt $script:Module $script:RecoveryContext $recovery.Data.RunId } | Should -Throw '*RestoreIdentityMismatch*'
        { Read-MsixReceipt $script:Module $script:RecoveryContext '..\elsewhere' } | Should -Throw '*InvalidRestoreRunId*'
    }
    It 'rejects altered backup names in a receipt' {
        $recovery = New-MsixReceipt $script:Module $script:RecoveryContext
        $recovery.Data.Entries[0].backup = '..\unexpected'
        Save-MsixReceipt $script:Module $recovery.Directory $recovery.Data
        { Read-MsixReceipt $script:Module $script:RecoveryContext $recovery.Data.RunId } | Should -Throw '*InvalidRestoreEntries*'
    }
    It 'rejects a receipt with an untyped in-flight marker' {
        $recovery = New-MsixReceipt $script:Module $script:RecoveryContext
        $recovery.Data.InFlight = 'false'
        Save-MsixReceipt $script:Module $recovery.Directory $recovery.Data
        { Read-MsixReceipt $script:Module $script:RecoveryContext $recovery.Data.RunId } | Should -Throw '*InvalidRestoreState*'
    }
}
