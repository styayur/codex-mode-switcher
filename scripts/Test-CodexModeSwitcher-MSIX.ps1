#requires -Version 7.4
<#
.SYNOPSIS
Record isolated Windows MSIX acceptance or restore a previous test selection.
.DESCRIPTION
The default operation only diagnoses the candidate. Run requires a separate
interactive test identity bound by the isolation JSON. See docs/MSIX-ACCEPTANCE.md.
Reports contain allowlisted observations. Private recovery bytes stay in the
test user's default Codex home.
#>
[CmdletBinding()]
param(
    [string]$Checkout = (Split-Path $PSScriptRoot),
    [string]$ExpectedCommit,
    [string]$IsolationConfigPath,
    [string]$OutputPath,
    [switch]$Run,
    [switch]$ProbeActivation,
    [string]$RestoreRunId
)

function Stop-MsixAcceptance {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Throws a classified exception without changing state.')]
    [CmdletBinding()]
    param([string]$Code)
    $exception = [InvalidOperationException]::new($Code)
    $exception.Data['AcceptanceCode'] = $Code
    throw $exception
}

function Get-MsixAcceptanceContext {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $machineGuid = [string](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name MachineGuid).MachineGuid
    $machineId = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($machineGuid))).ToLowerInvariant()
    $profilePath = [string](Get-ItemProperty ("HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\" + $identity.User.Value) -Name ProfileImagePath).ProfileImagePath
    $profilePath = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($profilePath))
    $environment = @{}
    foreach ($scope in @('Process', 'User', 'Machine')) {
        $environment[$scope] = [Environment]::GetEnvironmentVariable('CODEX_HOME', $scope)
    }
    [pscustomobject]@{
        MachineId = $machineId
        UserSid = $identity.User.Value
        SessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
        ProfileMatches = $profilePath.TrimEnd('\') -ieq [IO.Path]::GetFullPath($HOME).TrimEnd('\')
        DefaultHome = Join-Path $profilePath '.codex'
        HomeEnvironment = $environment
        Interactive = [Environment]::UserInteractive -and [Diagnostics.Process]::GetCurrentProcess().SessionId -gt 0
    }
}

function Get-MsixIsolationBlocker($Context, $Isolation) {
    $blockers = [Collections.Generic.List[string]]::new()
    if ($Isolation -isnot [Collections.IDictionary] -or $Isolation.SchemaVersion -ne 1) {
        return @('IsolationConfigRequired')
    }
    foreach ($role in @('Protected', 'Target')) {
        $binding = $Isolation[$role]
        if ($binding -isnot [Collections.IDictionary] -or $binding.MachineId -cnotmatch '^[a-f0-9]{64}$' -or
            $binding.UserSid -notmatch '^S-1-5-21-\d+-\d+-\d+-\d+$' -or
            ($binding.SessionId -isnot [long] -and $binding.SessionId -isnot [int]) -or
            $binding.SessionId -le 0) {
            $blockers.Add('Invalid' + $role + 'Binding')
        }
    }
    if ($blockers.Count) { return $blockers.ToArray() }
    if ($Context.MachineId -cne $Isolation.Target.MachineId -or
        $Context.UserSid -cne $Isolation.Target.UserSid -or
        $Context.SessionId -ne $Isolation.Target.SessionId) {
        $blockers.Add('TargetIdentityMismatch')
    }
    if ($Context.MachineId -ceq $Isolation.Protected.MachineId -and
        ($Context.UserSid -ceq $Isolation.Protected.UserSid -or $Context.SessionId -eq $Isolation.Protected.SessionId)) {
        $blockers.Add('ProtectedHostIdentity')
    }
    if (-not $Context.ProfileMatches) { $blockers.Add('ProfileIdentityMismatch') }
    foreach ($scope in @('Process', 'User', 'Machine')) {
        $value = $Context.HomeEnvironment[$scope]
        if ($value -and [IO.Path]::GetFullPath($value).TrimEnd('\', '/') -ine $Context.DefaultHome.TrimEnd('\', '/')) {
            $blockers.Add('CustomHome' + $scope)
        }
    }
    if (-not $Context.Interactive -or $Context.SessionId -le 0) { $blockers.Add('InteractiveSessionRequired') }
    return $blockers.ToArray()
}

function Invoke-MsixCandidate($Module, [hashtable]$Arguments) {
    & $Module { param($Options) Invoke-CodexMode @Options } $Arguments
}

function Add-MsixStep($Report, [string]$Name, $Result) {
    $record = [ordered]@{
        Step = $Name
        State = [string]$Result.State
        Code = [string]$Result.Code
        Committed = [bool]$Result.Committed
        ActivationAccepted = [bool]$Result.ActivationAccepted
        ActivationProcessId = $Result.ActivationProcessId
        LaunchVerified = [bool]$Result.LaunchVerified
        ProcessVerification = [string]$Result.ProcessVerification
        ProviderLoaded = [string]$Result.ProviderLoaded
        ReportedProvider = [string]$Result.Diagnostics.Provider
        ReportedModel = [string]$Result.Diagnostics.Model
        DesktopState = [string]$Result.Diagnostics.DesktopState
        DesktopStateReliable = [bool]$Result.Diagnostics.DesktopStateReliable
        IndependentProcessVerified = $false
        ProviderObservation = 'NotAttempted'
        ObservationMethod = $null
        ObservationTime = $null
    }
    $Report.Steps.Add($record)
    return $record
}

function Assert-MsixClosed($Module, [string]$AppId) {
    $result = Invoke-MsixCandidate $Module @{ Mode = 'Diagnose'; DesktopAppId = $AppId }
    if ($result.Diagnostics.DesktopState -cne 'Ready' -or -not $result.Diagnostics.DesktopStateReliable) {
        Stop-MsixAcceptance 'TestDesktopMustExitNormally'
    }
    if ($result.Diagnostics.RecoveryStatus -cne 'Clear') { Stop-MsixAcceptance 'CandidateRecoveryRequired' }
}

function Save-MsixReceipt($Module, [string]$Directory, $Receipt) {
    & $Module {
        param($ReceiptDirectory, $Data)
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes(($Data | ConvertTo-Json -Depth 8))
        Write-AtomicFile (Join-Path $ReceiptDirectory 'receipt.json') $bytes
    } $Directory $Receipt
}

function New-MsixReceipt {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The run entry point validates isolation and obtains operator consent before capture.')]
    [CmdletBinding()]
    param($Module, $Context)
    $runId = [guid]::NewGuid().ToString('N')
    $directory = Join-Path $Context.DefaultHome "mode-switcher\acceptance\$runId"
    & $Module { param($Path) Assert-RegularPath $Path } $directory
    [void][IO.Directory]::CreateDirectory($directory)
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @($Context.UserSid, 'S-1-5-18')) {
        $rule = [Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sid),
            [Security.AccessControl.FileSystemRights]::FullControl,
            [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit',
            [Security.AccessControl.PropagationFlags]::None,
            [Security.AccessControl.AccessControlType]::Allow)
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $directory -AclObject $acl
    $entries = & $Module {
        param($ReceiptDirectory)
        $modeContext = Get-ModeContext
        foreach ($role in $modeContext.Files.Keys) {
            $snapshot = Get-FileSnapshot $modeContext.Files[$role]
            if ($snapshot.Exists) {
                $backup = Join-Path $ReceiptDirectory "$role.before"
                $stream = [IO.File]::Open($backup, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                try { $stream.Write($snapshot.Bytes); $stream.Flush($true) } finally { $stream.Dispose() }
                if ((Get-FileSnapshot $backup).Hash -cne $snapshot.Hash) { throw 'AcceptanceBackupInvalid' }
            }
            @{ role = $role; before_hash = $snapshot.Hash; after_hash = $snapshot.Hash; backup = "$role.before" }
        }
    } $directory
    $receipt = @{
        SchemaVersion = 1
        RunId = $runId
        MachineId = $Context.MachineId
        UserSid = $Context.UserSid
        InFlight = $false
        RestoreStatus = 'Required'
        Entries = @($entries)
    }
    Save-MsixReceipt $Module $directory $receipt
    @{ Directory = $directory; Data = $receipt }
}

function Read-MsixReceipt($Module, $Context, [string]$RunId) {
    if ($RunId -cnotmatch '^[a-f0-9]{32}$') { Stop-MsixAcceptance 'InvalidRestoreRunId' }
    $directory = Join-Path $Context.DefaultHome "mode-switcher\acceptance\$RunId"
    $receipt = & $Module {
        param($ReceiptDirectory)
        (Get-FileSnapshot (Join-Path $ReceiptDirectory 'receipt.json')).Text | ConvertFrom-Json -AsHashtable
    } $directory
    if ($receipt.SchemaVersion -ne 1 -or $receipt.RunId -cne $RunId -or
        $receipt.MachineId -cne $Context.MachineId -or $receipt.UserSid -cne $Context.UserSid) {
        Stop-MsixAcceptance 'RestoreIdentityMismatch'
    }
    if ($receipt.InFlight -isnot [bool] -or $receipt.RestoreStatus -notin @('Required', 'Restored')) {
        Stop-MsixAcceptance 'InvalidRestoreState'
    }
    if (@($receipt.Entries).Count -ne 3 -or
        (@($receipt.Entries.role | Sort-Object) -join ',') -cne 'config,gpt,state') {
        Stop-MsixAcceptance 'InvalidRestoreEntries'
    }
    foreach ($entry in $receipt.Entries) {
        if ($entry.backup -cne ($entry.role + '.before') -or
            $entry.before_hash -cnotmatch '^(absent|[a-f0-9]{64})$' -or
            $entry.after_hash -cnotmatch '^(absent|[a-f0-9]{64})$') {
            Stop-MsixAcceptance 'InvalidRestoreEntries'
        }
    }
    @{ Directory = $directory; Data = $receipt }
}

function Invoke-MsixMutation($Module, $Recovery, [hashtable]$Arguments) {
    & $Module {
        param($Entries)
        $modeContext = Get-ModeContext
        foreach ($entry in $Entries) {
            if ((Get-FileSnapshot $modeContext.Files[$entry.role]).Hash -cne $entry.after_hash) {
                throw 'AcceptanceConcurrentChange'
            }
        }
    } $Recovery.Data.Entries
    $Recovery.Data.InFlight = $true
    Save-MsixReceipt $Module $Recovery.Directory $Recovery.Data
    $result = Invoke-MsixCandidate $Module $Arguments
    $updated = & $Module {
        param($Result, $Entries)
        $modeContext = Get-ModeContext
        $expected = @{}
        foreach ($entry in $Entries) { $expected[$entry.role] = $entry.after_hash }
        if ($Result.TransactionId) {
            if ($Result.TransactionId -cnotmatch '^[a-f0-9-]{32,36}$') { throw 'AcceptanceJournalInvalid' }
            $journal = (Get-FileSnapshot (Join-Path $modeContext.JournalDirectory ($Result.TransactionId + '.json'))).Text | ConvertFrom-Json -AsHashtable
            if ($journal.id -cne $Result.TransactionId -or $journal.status -notin @('Committed', 'RolledBack', 'Recovered')) {
                throw 'AcceptancePendingTransaction'
            }
            foreach ($file in $journal.files) {
                if (-not $expected.ContainsKey($file.role) -or $file.before_hash -cne $expected[$file.role]) {
                    throw 'AcceptanceJournalConflict'
                }
                if ($journal.status -ceq 'Committed') { $expected[$file.role] = $file.after_hash }
            }
        }
        foreach ($entry in $Entries) {
            if ((Get-FileSnapshot $modeContext.Files[$entry.role]).Hash -cne $expected[$entry.role]) {
                throw 'AcceptanceConcurrentChange'
            }
        }
        return $expected
    } $result $Recovery.Data.Entries
    foreach ($entry in $Recovery.Data.Entries) { $entry.after_hash = $updated[$entry.role] }
    $Recovery.Data.InFlight = $false
    Save-MsixReceipt $Module $Recovery.Directory $Recovery.Data
    return $result
}

function Restore-MsixSelection($Module, $Recovery, [string]$AppId) {
    if ($Recovery.Data.InFlight) { Stop-MsixAcceptance 'InterruptedMutationNeedsJournalReview' }
    Assert-MsixClosed $Module $AppId
    $outcome = & $Module {
        param($ReceiptDirectory, $Entries, $Aumid)
        $modeContext = Get-ModeContext
        Assert-RegularPath $modeContext.LockPath
        $lock = [IO.File]::Open($modeContext.LockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try {
            $identity = Get-DesktopIdentity '' $Aumid
            $desktop = Get-DesktopState $identity
            if (-not $identity.Reliable -or -not $desktop.Reliable -or $desktop.State -cne 'Ready' -or
                @(Get-PendingTransaction $modeContext).Count) { throw 'AcceptanceRestoreUnsafe' }
            $modeContext.BackupDirectory = $ReceiptDirectory
            Undo-TransactionWrite $modeContext $Entries
        } finally { $lock.Dispose() }
    } $Recovery.Directory $Recovery.Data.Entries $AppId
    if ($outcome -cne 'Restored') { Stop-MsixAcceptance ('Restore' + $outcome) }
    $Recovery.Data.RestoreStatus = 'Restored'
    Save-MsixReceipt $Module $Recovery.Directory $Recovery.Data
    return 'Restored'
}

function Test-MsixProcessIsolation($Context, $Identity, [datetime]$Started) {
    $matchedProcesses = @(Get-CimInstance Win32_Process -Filter "SessionId=$($Context.SessionId)" -Property ProcessId,SessionId,ExecutablePath,CreationDate |
        Where-Object {
            $_.SessionId -eq $Context.SessionId -and $_.ExecutablePath -ieq $Identity.ExecutablePath -and
            $null -ne $_.CreationDate -and
            $_.CreationDate.ToUniversalTime() -ge $Started.ToUniversalTime().AddSeconds(-2)
        })
    foreach ($process in $matchedProcesses) {
        $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid
        if ($owner.ReturnValue -eq 0 -and $owner.Sid -ceq $Context.UserSid) { return $true }
    }
    return $false
}

function Invoke-MsixPackageActivation($Module, $Context, $Identity) {
    & $Module {
        param($HomePath, $DesktopIdentity)
        $modeContext = @{ Home = $HomePath }
        Assert-DesktopHomeBinding $modeContext $DesktopIdentity
        Invoke-DesktopLaunch $modeContext $DesktopIdentity 90 {}
    } $Context.DefaultHome $Identity
}

function Invoke-MsixActivationProbe($Module, $Context, $Report, $Identity, $Diagnostic) {
    Assert-MsixClosed $Module $Identity.Aumid
    $started = [datetime]::UtcNow
    $observed = Invoke-MsixPackageActivation $Module $Context $Identity
    $result = [pscustomobject]@{
        State = 'ActivationObserved'
        Code = 'ActivationObserved'
        Committed = $false
        ActivationAccepted = $true
        ActivationProcessId = $observed.ActivationProcessId
        LaunchVerified = $observed.ProcessVerification -ceq 'Verified'
        ProcessVerification = $observed.ProcessVerification
        ProviderLoaded = 'NotVerified'
        Diagnostics = $Diagnostic.Diagnostics
    }
    $step = Add-MsixStep $Report 'ActivationProbe' $result
    $step.IndependentProcessVerified = Test-MsixProcessIsolation $Context $Identity $started
    if (-not $result.LaunchVerified -or -not $step.IndependentProcessVerified) {
        Stop-MsixAcceptance 'IndependentProcessNotVerified'
    }
    $Report.Result = 'ActivationVerified'
}

function Invoke-MsixSelection($Module, $Context, $Recovery, $Report, $Identity, [string]$Mode, $Expected) {
    Assert-MsixClosed $Module $Identity.Aumid
    $arguments = @{ Mode = $Mode; DesktopAppId = $Identity.Aumid; Launch = $true; TasksStopped = $true; NonInteractive = $true; LaunchTimeoutSeconds = 90 }
    $preview = Invoke-MsixCandidate $Module ($arguments + @{ DryRun = $true })
    if (-not $preview.CanProceed -or $preview.Committed) { Stop-MsixAcceptance 'LaunchPreviewRefused' }
    $started = [datetime]::UtcNow
    $result = Invoke-MsixMutation $Module $Recovery $arguments
    $record = Add-MsixStep $Report $Mode $result
    if ($result.State -cne 'LaunchVerified' -or -not $result.Committed -or -not $result.ActivationAccepted -or
        -not $result.LaunchVerified -or $result.ProcessVerification -cne 'Verified' -or $result.ProviderLoaded -cne 'NotVerified') {
        Stop-MsixAcceptance 'LaunchAcceptanceFailed'
    }
    $record.IndependentProcessVerified = Test-MsixProcessIsolation $Context $Identity $started
    if (-not $record.IndependentProcessVerified) { Stop-MsixAcceptance 'IndependentProcessNotVerified' }
    $readback = Invoke-MsixCandidate $Module @{ Mode = 'Diagnose'; DesktopAppId = $Identity.Aumid }
    if ($readback.Diagnostics.DesktopState -cne 'Running' -or -not $readback.Diagnostics.DesktopStateReliable -or
        $readback.Diagnostics.Provider -cne $result.Diagnostics.Provider -or
        $readback.Diagnostics.Model -cne $result.Diagnostics.Model -or $readback.Diagnostics.RecoveryStatus -cne 'Clear') {
        Stop-MsixAcceptance 'ReadbackMismatch'
    }
    if ($Mode -ceq 'DeepSeek' -and
        ($readback.Diagnostics.Provider -cne $Expected.CustomProvider -or $readback.Diagnostics.Model -cne $Expected.CustomModel)) {
        Stop-MsixAcceptance 'CustomSelectionMismatch'
    }
    if ($Mode -ceq 'GPT' -and
        ($readback.Diagnostics.Provider -notin @('openai', 'openai (default)') -or $readback.Diagnostics.LoginRule -cne 'chatgpt')) {
        Stop-MsixAcceptance 'NativeSelectionMismatch'
    }
    Write-Host "In the isolated Desktop, start a new synthetic task using the expected $Mode provider and model. Confirm the task used that provider, model and authentication through task execution details, provider usage or direct routing evidence."
    $method = Read-Host 'Enter the evidence method, ProviderUsage or DirectRouting'
    if ($method -cnotin @('ProviderUsage', 'DirectRouting')) { Stop-MsixAcceptance 'ProviderEvidenceMethodRequired' }
    if ((Read-Host "Type VERIFIED $Mode only after observing the request, provider and model") -cne "VERIFIED $Mode") {
        Stop-MsixAcceptance 'ProviderObservationMissing'
    }
    $record.ProviderObservation = 'VerifiedByOperator'
    $record.ObservationMethod = $method
    $record.ObservationTime = [DateTimeOffset]::UtcNow.ToString('o')
    [void](Read-Host 'Finish the synthetic task and exit the isolated Desktop normally, then press Enter')
    Assert-MsixClosed $Module $Identity.Aumid
    return [string]$readback.Diagnostics.Model
}

function Invoke-MsixAcceptance {
    [CmdletBinding()]
    param(
        [string]$Checkout = (Split-Path $PSScriptRoot),
        [string]$ExpectedCommit,
        [string]$IsolationConfigPath,
        [Parameter(Mandatory)][string]$OutputPath,
        [switch]$Run,
        [switch]$ProbeActivation,
        [string]$RestoreRunId
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $report = [ordered]@{
        SchemaVersion = 2
        EvidenceType = 'MsixAcceptance'
        SourceCommit = $null
        Started = [DateTimeOffset]::UtcNow.ToString('o')
        Result = 'Blocked'
        EndToEnd = 'NotRun'
        MsixAcceptanceComplete = $false
        ReleaseEligible = $false
        Blockers = [Collections.Generic.List[string]]::new()
        Steps = [Collections.Generic.List[object]]::new()
        RestoreStatus = 'NotRequired'
    }
    $outputFile = [IO.Path]::GetFullPath($OutputPath)
    $checkoutDirectory = [IO.Path]::GetFullPath($Checkout).TrimEnd('\', '/')
    if ($outputFile.Equals($checkoutDirectory, [StringComparison]::OrdinalIgnoreCase) -or
        $outputFile.StartsWith($checkoutDirectory + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'OutputPath must be outside the candidate checkout.'
    }
    $stream = [IO.File]::Open($outputFile, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
    $module = $null
    $recovery = $null
    $identity = $null
    try {
        if (-not $IsWindows) { Stop-MsixAcceptance 'WindowsRequired' }
        $requestedActions = @([bool]$Run, [bool]$ProbeActivation, [bool]$RestoreRunId)
        if (@($requestedActions | Where-Object { $_ }).Count -gt 1) {
            Stop-MsixAcceptance 'ConflictingActions'
        }
        $context = Get-MsixAcceptanceContext
        $report.Context = [ordered]@{
            MachineId = $context.MachineId
            UserSid = $context.UserSid
            SessionId = $context.SessionId
            ProfileMatches = $context.ProfileMatches
            Interactive = $context.Interactive
        }
        $isolation = if ($IsolationConfigPath) { Get-Content -LiteralPath $IsolationConfigPath -Raw | ConvertFrom-Json -AsHashtable } else { $null }
        foreach ($blocker in @(Get-MsixIsolationBlocker $context $isolation)) { $report.Blockers.Add($blocker) }
        $report.IsolationEstablished = $report.Blockers.Count -eq 0
        if (($Run -or $ProbeActivation -or $RestoreRunId) -and $report.Blockers.Count) { Stop-MsixAcceptance 'IsolationNotEstablished' }
        $credentials = if ($null -ne $isolation -and $isolation.Credentials -is [Collections.IDictionary]) {
            $isolation.Credentials
        } else { @{} }
        $report.CredentialReadiness = [ordered]@{}
        foreach ($name in @('TestIdentityAuthorized', 'GptLoginReady', 'CustomProviderReady')) {
            $report.CredentialReadiness[$name] = $credentials[$name] -is [bool] -and $credentials[$name]
        }
        if ($ExpectedCommit -cnotmatch '^[a-f0-9]{40}$') { Stop-MsixAcceptance 'ExpectedCommitRequired' }
        $resolved = (Resolve-Path -LiteralPath $Checkout).Path
        $commit = [string](& git -C $resolved rev-parse HEAD 2>$null)
        if ($LASTEXITCODE -ne 0 -or $commit -cne $ExpectedCommit) { Stop-MsixAcceptance 'CandidateCommitMismatch' }
        $report.SourceCommit = $commit
        $changes = @(& git -C $resolved status --porcelain 2>$null)
        if ($LASTEXITCODE -ne 0 -or $changes.Count) { Stop-MsixAcceptance 'CandidateCheckoutDirty' }
        $module = Import-Module (Join-Path $resolved 'src\CodexMode.psm1') -PassThru -Force
        $diagnostic = Invoke-MsixCandidate $module @{ Mode = 'Diagnose' }
        foreach ($property in @('ActivationAccepted', 'ActivationProcessId', 'ProcessVerification')) {
            if ($null -eq $diagnostic.PSObject.Properties[$property]) { Stop-MsixAcceptance 'CandidateContractUnsupported' }
        }
        [void](Add-MsixStep $report 'Preflight' $diagnostic)
        $identity = $diagnostic.Diagnostics.Desktop
        $report.PackageVersion = [string]$identity.Version
        if ($identity.Kind -cne 'Msix' -or -not $identity.Reliable -or $identity.State -cne 'Installed' -or
            $identity.PackageFamily -cne 'OpenAI.Codex_2p2nqsd0c76g0' -or
            [version]$identity.Version -lt [version]'26.1029.7803.0') { Stop-MsixAcceptance 'SupportedMsixRequired' }
        if (-not $Run -and -not $ProbeActivation -and -not $RestoreRunId) {
            $report.Result = 'ReadOnly'
            return $report
        }
        if ($ProbeActivation) {
            if (-not $report.CredentialReadiness.TestIdentityAuthorized) { Stop-MsixAcceptance 'TestIdentityAuthorizationRequired' }
            Invoke-MsixActivationProbe $module $context $report $identity $diagnostic
            return $report
        }
        Assert-MsixClosed $module $identity.Aumid
        if ($RestoreRunId) {
            $report.RestoreStatus = 'Required'
            $recovery = Read-MsixReceipt $module $context $RestoreRunId
            $report.RecoveryRunId = $recovery.Data.RunId
            $report.RestoreStatus = 'Required'
            $report.RestoreStatus = Restore-MsixSelection $module $recovery $identity.Aumid
            $report.Result = 'Restored'
            return $report
        }
        if (-not $diagnostic.Diagnostics.ConfigPresent -or -not $diagnostic.Diagnostics.ConfigValid -or
            $diagnostic.Diagnostics.ActiveProfile) { Stop-MsixAcceptance 'TestConfigInvalid' }
        if ($isolation.Credentials -isnot [Collections.IDictionary] -or $isolation.Expected -isnot [Collections.IDictionary]) {
            Stop-MsixAcceptance 'AuthorizedTestCredentialsRequired'
        }
        foreach ($name in @('TestIdentityAuthorized', 'GptLoginReady', 'CustomProviderReady')) {
            if ($isolation.Credentials[$name] -isnot [bool] -or -not $isolation.Credentials[$name]) {
                Stop-MsixAcceptance 'AuthorizedTestCredentialsRequired'
            }
        }
        foreach ($name in @('CustomProvider', 'CustomModel')) {
            if ($isolation.Expected[$name] -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._/-]{0,99}$' -or
                $isolation.Expected[$name] -match '(?i)(sk-|token|secret|api.?key)') { Stop-MsixAcceptance 'ExpectedSelectionRequired' }
        }
        $report.CredentialConfiguration = @(
            foreach ($name in $isolation.Credentials.EnvironmentVariableNames) {
                if ($name -cnotmatch '^[A-Z_][A-Z0-9_]{0,127}$') { Stop-MsixAcceptance 'InvalidCredentialConfigurationName' }
                $presence = [ordered]@{ Name = $name }
                foreach ($scope in @('Process', 'User', 'Machine')) {
                    $presence[$scope + 'Present'] = -not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name, $scope))
                }
                $presence
            }
        )
        if ([Console]::IsInputRedirected) { Stop-MsixAcceptance 'InteractiveConsoleRequired' }
        if ((Read-Host 'Confirm this isolated test identity is authorized and idle. Type ISOLATED') -cne 'ISOLATED') {
            Stop-MsixAcceptance 'OperatorCancelled'
        }
        $recovery = New-MsixReceipt $module $context
        $report.RecoveryRunId = $recovery.Data.RunId
        $report.RestoreStatus = 'Required'
        $report.EndToEnd = 'Incomplete'
        $report.Result = 'Incomplete'
        if ($diagnostic.Diagnostics.SavedProviderState -cne 'Valid') {
            if ($diagnostic.Diagnostics.Provider -cne $isolation.Expected.CustomProvider -or
                $diagnostic.Diagnostics.Model -cne $isolation.Expected.CustomModel) { Stop-MsixAcceptance 'WorkingCustomSelectionRequired' }
            $capture = Invoke-MsixMutation $module $recovery @{ Mode = 'Init'; NonInteractive = $true; DesktopAppId = $identity.Aumid }
            [void](Add-MsixStep $report 'Save test provider' $capture)
            if (-not $capture.Committed -or $capture.State -ceq 'Failed') { Stop-MsixAcceptance 'ProviderCaptureFailed' }
        }
        $firstModel = Invoke-MsixSelection $module $context $recovery $report $identity 'GPT' $isolation.Expected
        $null = Invoke-MsixSelection $module $context $recovery $report $identity 'DeepSeek' $isolation.Expected
        $lastModel = Invoke-MsixSelection $module $context $recovery $report $identity 'GPT' $isolation.Expected
        if ($firstModel -cne $lastModel) { Stop-MsixAcceptance 'NativeRoundTripMismatch' }
        $report.EndToEnd = 'ProviderRoundTripObserved'
    } catch {
        $code = $_.Exception.Data['AcceptanceCode']
        if (-not $code) { $code = 'AcceptanceOperationFailed' }
        if (-not $report.Blockers.Contains([string]$code)) { $report.Blockers.Add([string]$code) }
        if ($report.EndToEnd -cne 'NotRun') { $report.Result = 'Failed' }
        $report.ErrorType = $_.Exception.GetType().Name
    } finally {
        if ($null -ne $recovery -and -not $RestoreRunId) {
            try { $report.RestoreStatus = Restore-MsixSelection $module $recovery $identity.Aumid }
            catch {
                $report.RestoreStatus = 'Required'
                $report.Result = 'Failed'
                $code = $_.Exception.Data['AcceptanceCode']
                $report.Blockers.Add($(if ($code) { [string]$code } else { 'RestoreOperationFailed' }))
            }
        }
        if ($report.EndToEnd -ceq 'ProviderRoundTripObserved' -and $report.RestoreStatus -ceq 'Restored' -and $report.Blockers.Count -eq 0) {
            $report.Result = 'Pass'
            $report.EndToEnd = 'VerifiedByOperator'
            $report.MsixAcceptanceComplete = $true
        }
        $report.Finished = [DateTimeOffset]::UtcNow.ToString('o')
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes(($report | ConvertTo-Json -Depth 8))
        try { $stream.Write($bytes); $stream.Flush($true) } finally { $stream.Dispose() }
        if ($null -ne $module) { Remove-Module $module }
    }
    return $report
}

if ($MyInvocation.InvocationName -ne '.') {
    if (-not $OutputPath) { throw 'OutputPath is required and must name a new report outside the candidate checkout.' }
    $result = Invoke-MsixAcceptance @PSBoundParameters
    $result | ConvertTo-Json -Depth 8
    if ($result.Result -notin @('ReadOnly', 'ActivationVerified', 'Pass', 'Restored')) { exit 2 }
}
