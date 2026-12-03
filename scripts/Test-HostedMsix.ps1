#requires -Version 7.4
<#
.SYNOPSIS
Qualify the real official MSIX on a fresh, disposable GitHub Windows runner.
.DESCRIPTION
Uses synthetic configuration and a loopback endpoint. No task is submitted and no
credential store is read. Provider loading and complete acceptance remain unverified.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$OutputDirectory,
    [string]$SourceCommit = $env:GITHUB_SHA
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'Test-CodexModeSwitcher-MSIX.ps1')

function Initialize-HostedIdentityTrace($Module, $Report) {
    & $Module {
        param($Queries)
        $script:HostedOriginalIdentity = ${function:Get-DesktopIdentity}
        $script:HostedIdentityQueries = $Queries
        Set-Item Function:script:Get-DesktopIdentity {
            param([string]$DesktopPath, [string]$DesktopAppId)
            $timer = [Diagnostics.Stopwatch]::StartNew()
            $identity = & $script:HostedOriginalIdentity $DesktopPath $DesktopAppId
            $script:HostedIdentityQueries.Add([ordered]@{
                ObservedAt = [DateTimeOffset]::UtcNow.ToString('o')
                DurationMilliseconds = $timer.ElapsedMilliseconds
                State = $identity.State
                Reason = $identity.Reason
                Reliable = $identity.Reliable
                Kind = $identity.Kind
                Aumid = $identity.Aumid
                ExecutablePath = $identity.ExecutablePath
                PackageFamily = $identity.PackageFamily
                Version = $identity.Version
            })
            return $identity
        }
    } $Report.NativeIdentityQueries
}

function Restore-HostedIdentityQuery($Module) {
    & $Module {
        Set-Item Function:script:Get-DesktopIdentity $script:HostedOriginalIdentity
        Remove-Variable HostedOriginalIdentity,HostedIdentityQueries -Scope Script
    }
}

function Get-HostedProcessSnapshot($Context, $Identity, [datetime]$Started, $Report) {
    # A child may exit between enumeration and GetOwnerSid. Retry the entire
    # snapshot so no partially verified inventory reaches a window operation.
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        $verified = [Collections.Generic.List[object]]::new()
        $failureCode = 'ProcessEnumerationUnavailable'
        try {
            $items = @(Get-CimInstance Win32_Process -Filter "SessionId=$($Context.SessionId)" `
                -Property ProcessId,ExecutablePath,SessionId,CreationDate -OperationTimeoutSec 5 -ErrorAction Stop |
                Where-Object { $_.ExecutablePath -ieq $Identity.ExecutablePath })
            foreach ($item in $items) {
                $failureCode = 'ProcessOwnerUnavailable'
                $owner = Invoke-CimMethod -InputObject $item -MethodName GetOwnerSid -OperationTimeoutSec 5 -ErrorAction Stop
                if ($owner.ReturnValue -ne 0) { throw 'ProcessOwnerUnavailable' }
                if ($owner.Sid -cne $Context.UserSid -or $item.SessionId -ne $Context.SessionId -or
                    $null -eq $item.CreationDate -or
                    $item.CreationDate.ToUniversalTime() -lt $Started.ToUniversalTime().AddSeconds(-2)) {
                    Stop-MsixAcceptance 'OwnedTestProcessRequired'
                }
                $failureCode = 'ProcessSnapshotChanged'
                $process = Get-Process -Id $item.ProcessId -ErrorAction SilentlyContinue
                if ($null -eq $process) { continue }
                if ($process.SessionId -ne $item.SessionId -or $process.Path -ine $item.ExecutablePath -or
                    [Math]::Abs(($process.StartTime.ToUniversalTime() - $item.CreationDate.ToUniversalTime()).TotalMilliseconds) -gt 1) {
                    Stop-MsixAcceptance 'OwnedTestProcessRequired'
                }
                $verified.Add([pscustomobject]@{
                    Process = $process; ProcessId = $item.ProcessId; ExecutablePath = $item.ExecutablePath
                    CreationDate = $item.CreationDate; SessionId = $item.SessionId; UserSid = $owner.Sid
                })
            }
            return $verified.ToArray()
        } catch {
            foreach ($record in $verified) { $record.Process.Dispose() }
            if ($_.Exception.Data['AcceptanceCode']) { throw }
            $Report.ProcessSnapshotRetries.Add([ordered]@{
                Attempt = $attempt; Code = $failureCode
                ErrorType = $_.Exception.GetType().FullName
                HResult = '0x{0:X8}' -f $_.Exception.HResult
            })
            if ($attempt -eq 5) { Stop-MsixAcceptance $failureCode }
            Start-Sleep -Milliseconds 250
        }
    }
}

function Get-HostedFailureCode($Record) {
    foreach ($name in @('AcceptanceCode', 'Code')) {
        $code = [string]$Record.Exception.Data[$name]
        if ($code -cmatch '^[A-Za-z][A-Za-z0-9]+$') { return $code }
    }
    if ($Record.Exception.Message -cmatch '^[A-Za-z][A-Za-z0-9]+$') { return $Record.Exception.Message }
    return 'HostedNativeOperationFailed'
}

function Invoke-HostedUnknownRetry($Module, $Recovery, [hashtable]$Arguments, $Report) {
    # Only metadata observations are fault-injected. Activation and the
    # eventual process identity queries still call the unmodified native code.
    & $Module {
        $script:HostedOriginalActivation = ${function:Request-DesktopActivation}
        $script:HostedOriginalEvidence = ${function:Get-ActivationProcessEvidence}
        $script:HostedOriginalState = ${function:Get-DesktopState}
        $script:HostedFaultActive = $false
        $script:HostedEvidenceMisses = 0
        $script:HostedStateMisses = 0
        Set-Item Function:script:Request-DesktopActivation {
            param($Context, $Identity)
            $activationPid = & $script:HostedOriginalActivation $Context $Identity
            $script:HostedFaultActive = $true
            return $activationPid
        }
        Set-Item Function:script:Get-ActivationProcessEvidence {
            param([int]$ProcessId, $Identity)
            if ($script:HostedFaultActive -and $script:HostedEvidenceMisses -lt 2) {
                $script:HostedEvidenceMisses++
                return [pscustomobject]@{
                    State = 'Unknown'; Reliable = $false; Reason = 'ControlledAcceptanceQueryFailure'; ProcessId = $ProcessId
                }
            }
            & $script:HostedOriginalEvidence $ProcessId $Identity
        }
        Set-Item Function:script:Get-DesktopState {
            param($Identity)
            if ($script:HostedFaultActive -and $script:HostedStateMisses -lt 2) {
                $script:HostedStateMisses++
                return [pscustomobject]@{ State = 'Unknown'; Reliable = $false; ProcessIds = @(); TaskActivity = 'Unknown' }
            }
            & $script:HostedOriginalState $Identity
        }
    }
    try {
        Invoke-MsixMutation $Module $Recovery $Arguments
    } finally {
        $Report.ControlledUnknownRetry = & $Module {
            Set-Item Function:script:Request-DesktopActivation $script:HostedOriginalActivation
            Set-Item Function:script:Get-ActivationProcessEvidence $script:HostedOriginalEvidence
            Set-Item Function:script:Get-DesktopState $script:HostedOriginalState
            [ordered]@{
                EvidenceType = 'ControlledMetadataFaultInjectionWithRealMsixActivation'
                ActivationCalled = $script:HostedFaultActive
                InjectedActivationQueryMisses = $script:HostedEvidenceMisses
                InjectedStateMisses = $script:HostedStateMisses
                NativeFunctionsRestored = $true
            }
        }
    }
}

function Close-HostedTestDesktop($Module, $Context, $Identity, [datetime]$Started, $Report) {
    if (-not ('HostedMsix.WindowIdentity' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace HostedMsix {
    public static class WindowIdentity {
        [StructLayout(LayoutKind.Sequential)]
        public struct Rectangle { public int Left; public int Top; public int Right; public int Bottom; }
        [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr window, out Rectangle rectangle);
        [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);
        public static uint ForegroundProcessId() {
            uint processId;
            GetWindowThreadProcessId(GetForegroundWindow(), out processId);
            return processId;
        }
    }
}
'@
    }
    $attempt = [ordered]@{
        Started = [DateTimeOffset]::UtcNow.ToString('o')
        WindowObserved = $false
        WindowImage = $null
        WindowObservation = $null
        QuitRequested = $false
        CloseRequested = $false
        ExitVerified = $false
        ProcessIds = @()
        FailureCode = $null
    }
    $Report.NormalExitAttempts.Add($attempt)
    try {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        do {
            $snapshot = @(Get-HostedProcessSnapshot $Context $Identity $Started $Report)
            $processes = @($snapshot | ForEach-Object { $_.Process })
            $attempt.ProcessIds = @($snapshot | ForEach-Object { $_.ProcessId })
            $windows = @($processes | Where-Object { $_.MainWindowHandle -ne 0 })
            if (-not $processes.Count -or $windows.Count) { break }
            Start-Sleep -Milliseconds 500
        } while ($timer.Elapsed.TotalSeconds -lt 60)
        $attempt.WindowObserved = $windows.Count -gt 0
        if ($windows.Count) {
            $observationPath = Join-Path $OutputDirectory ("desktop-ui-{0}.json" -f $Report.NormalExitAttempts.Count)
            & powershell.exe -NoProfile -File (Join-Path $PSScriptRoot 'Get-HostedMsixWindow.ps1') `
                -ProcessId $windows[0].Id -WindowHandle $windows[0].MainWindowHandle.ToInt64() -OutputPath $observationPath
            $attempt.WindowObservation = Split-Path $observationPath -Leaf
            Add-Type -AssemblyName System.Drawing
            $rectangle = [HostedMsix.WindowIdentity+Rectangle]::new()
            if ([HostedMsix.WindowIdentity]::GetWindowRect($windows[0].MainWindowHandle, [ref]$rectangle)) {
                $width = $rectangle.Right - $rectangle.Left
                $height = $rectangle.Bottom - $rectangle.Top
                if ($width -gt 0 -and $height -gt 0) {
                    $imagePath = Join-Path $OutputDirectory ("desktop-window-{0}.png" -f $Report.NormalExitAttempts.Count)
                    $bitmap = [Drawing.Bitmap]::new($width, $height)
                    $graphics = [Drawing.Graphics]::FromImage($bitmap)
                    try {
                        $graphics.CopyFromScreen($rectangle.Left, $rectangle.Top, 0, 0, $bitmap.Size)
                        $bitmap.Save($imagePath, [Drawing.Imaging.ImageFormat]::Png)
                        $attempt.WindowImage = Split-Path $imagePath -Leaf
                    } finally { $graphics.Dispose(); $bitmap.Dispose() }
                }
            }
        }
        foreach ($process in $windows) {
            # The documented Quit shortcut is sent only to the owned foreground
            # window on this disposable runner. It never targets the host desktop.
            $shell = New-Object -ComObject WScript.Shell
            try {
                if ($shell.AppActivate($process.Id)) {
                    Start-Sleep -Milliseconds 300
                    if ([HostedMsix.WindowIdentity]::ForegroundProcessId() -eq $process.Id) {
                        $shell.SendKeys('^q')
                        $attempt.QuitRequested = $true
                    }
                }
            } finally { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell) }
        }
        if ($attempt.QuitRequested) { Start-Sleep -Seconds 5 }
        foreach ($process in @(Get-HostedProcessSnapshot $Context $Identity $Started $Report | ForEach-Object { $_.Process })) {
            if ($process.MainWindowHandle -ne 0) {
                $attempt.CloseRequested = $process.CloseMainWindow() -or $attempt.CloseRequested
            }
        }
        & $Module { param($DesktopIdentity) Wait-DesktopExit $DesktopIdentity 45 } $Identity | Out-Null
        $attempt.ExitVerified = $true
    } catch {
        $attempt.FailureCode = Get-HostedFailureCode $_
        throw
    } finally {
        $attempt.Finished = [DateTimeOffset]::UtcNow.ToString('o')
    }
}

function Get-HostedManagedFileObservation($Module, $Recovery) {
    & $Module {
        param($Entries)
        $context = Get-ModeContext
        foreach ($entry in $Entries) {
            $snapshot = Get-FileSnapshot $context.Files[$entry.role]
            $observation = [ordered]@{
                Role = $entry.role
                ExpectedHash = $entry.after_hash
                ActualHash = $snapshot.Hash
                Matches = $snapshot.Hash -ceq $entry.after_hash
            }
            if ($entry.role -ceq 'config' -and $snapshot.Exists) {
                # Only field names are retained. Config values and credential
                # stores are never included in hosted diagnostic evidence.
                $observation.Structure = @($snapshot.Text -split '\r?\n' | ForEach-Object {
                    if ($_ -cmatch '^\s*(\[[a-zA-Z0-9_.-]+\])\s*$') { $Matches[1] }
                    elseif ($_ -cmatch '^\s*([a-zA-Z0-9_.-]+)\s*=') { $Matches[1] }
                })
            }
            $observation
        }
    } $Recovery.Data.Entries
}

function Get-HostedConfigFingerprint($Module, [string]$Mode) {
    & $Module {
        param([string]$PlannedMode)
        $context = Get-ModeContext
        $snapshot = Get-FileSnapshot $context.Files.config
        $text = $snapshot.Text
        $hash = $snapshot.Hash
        if ($PlannedMode) {
            # Capture the expected committed selection before Desktop can add
            # settings. The recovery receipt later verifies this exact hash.
            $plan = Get-SwitchPlan $context $PlannedMode
            $write = @($plan.Writes | Where-Object { $_.Role -ceq 'config' })
            if ($write.Count) {
                $text = [Text.Encoding]::UTF8.GetString($write[0].Bytes)
                $hash = $write[0].Hash
            }
        }
        Assert-ConfigShape $text
        $selection = [ordered]@{}
        foreach ($key in $SwitchKeys) { $selection[$key] = Get-RootValue $text $key }
        $provider = $selection.model_provider
        $selection.ProviderTable = if ($provider) {
            @((Edit-ProviderTable $text $provider -Extract) -split '\r?\n' |
                ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') }) -join "`n"
        } else { '' }
        [pscustomobject]@{
            Hash = $hash
            SelectionHash = Get-ByteHash ([Text.Encoding]::UTF8.GetBytes(($selection | ConvertTo-Json -Compress)))
        }
    } $Mode
}

function Update-HostedFixtureReceipt {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The hosted entry point authorizes synthetic fixture recovery and this helper enforces the disposable-runner gate.')]
    [CmdletBinding()]
    param($Module, $Recovery, $Baseline, [string]$AppId)
    # A fresh app can add its own integration settings while running. Only the
    # disposable hosted fixture adopts those bytes after normal exit. Selected
    # provider/auth/model fields and the switcher's state must still match.
    if ($env:GITHUB_ACTIONS -cne 'true' -or $env:RUNNER_ENVIRONMENT -cne 'github-hosted') {
        Stop-MsixAcceptance 'DisposableHostedRunnerRequired'
    }
    if ($Recovery.Data.InFlight) { Stop-MsixAcceptance 'InterruptedMutationNeedsJournalReview' }
    Assert-MsixClosed $Module $AppId
    $entry = @($Recovery.Data.Entries | Where-Object { $_.role -ceq 'config' })[0]
    if ($Baseline.Hash -cne $entry.after_hash) { Stop-MsixAcceptance 'HostedBaselineMismatch' }
    foreach ($file in @(Get-HostedManagedFileObservation $Module $Recovery)) {
        if ($file.Role -cne 'config' -and -not $file.Matches) { Stop-MsixAcceptance 'HostedStateChanged' }
    }
    $current = Get-HostedConfigFingerprint $Module
    if ($current.SelectionHash -cne $Baseline.SelectionHash) { Stop-MsixAcceptance 'HostedSelectionChanged' }
    $observation = [ordered]@{
        EvidenceType = 'DisposableFixturePostExitObservation'
        BeforeHash = $Baseline.Hash
        AfterHash = $current.Hash
        ConfigBytesChanged = $Baseline.Hash -cne $current.Hash
        ManagedSelectionMatches = $true
        SwitcherStateMatches = $true
    }
    $entry.after_hash = $current.Hash
    Save-MsixReceipt $Module $Recovery.Directory $Recovery.Data
    return $observation
}

if ($MyInvocation.InvocationName -eq '.') { return }

$report = [ordered]@{
    SchemaVersion = 1
    EvidenceType = 'HostedOfficialMsix'
    SourceCommit = $SourceCommit
    WorkflowCommit = $env:GITHUB_SHA
    RunId = $env:GITHUB_RUN_ID
    Started = [DateTimeOffset]::UtcNow.ToString('o')
    Result = 'Failed'
    EndToEnd = 'NotRun'
    EndToEndScope = 'Official MSIX configuration, activation, process identity, normal exit, and restoration'
    ProviderInference = 'NotRun'
    ProviderLoaded = 'NotVerified'
    MsixAcceptanceComplete = $false
    ReleaseEligible = $false
    RestoreStatus = 'NotRequired'
    RealMsixRoundTripComplete = $false
    Steps = [Collections.Generic.List[object]]::new()
    NormalExitAttempts = [Collections.Generic.List[object]]::new()
    ProcessSnapshotRetries = [Collections.Generic.List[object]]::new()
    NativeIdentityQueries = [Collections.Generic.List[object]]::new()
    ManagedFileObservations = [Collections.Generic.List[object]]::new()
    Blockers = [Collections.Generic.List[string]]::new()
}
$module = $null
$recovery = $null
$identity = $null
$server = $null
$identityTraceInitialized = $false
$started = [datetime]::UtcNow
try {
    if (-not $IsWindows -or $env:GITHUB_ACTIONS -cne 'true' -or $env:RUNNER_ENVIRONMENT -cne 'github-hosted') {
        throw 'DisposableHostedRunnerRequired'
    }
    $checkout = Split-Path $PSScriptRoot
    if ($SourceCommit -cnotmatch '^[a-f0-9]{40}$' -or
        ([string](& git -C $checkout rev-parse HEAD)) -cne $SourceCommit -or
        @(& git -C $checkout status --porcelain).Count) { throw 'CleanExactCommitRequired' }
    $context = Get-MsixAcceptanceContext
    $report.Context = $context | Select-Object MachineId,UserSid,SessionId,ProfileMatches,Interactive
    if (-not $context.ProfileMatches -or -not $context.Interactive) { throw 'InteractiveProfileRequired' }
    if (@($context.HomeEnvironment.Values | Where-Object { $_ }).Count) { throw 'DefaultHomeRequired' }
    $configPath = Join-Path $context.DefaultHome 'config.toml'
    $authPath = Join-Path $context.DefaultHome 'auth.json'
    $report.CredentialsPresentBefore = Test-Path -LiteralPath $authPath
    if ($report.CredentialsPresentBefore -or (Test-Path -LiteralPath $configPath) -or
        (Test-Path -LiteralPath (Join-Path $context.DefaultHome 'mode-switcher'))) { throw 'FreshTestProfileRequired' }
    $module = Import-Module (Join-Path $checkout 'src/CodexMode.psm1') -Force -PassThru
    Initialize-HostedIdentityTrace $module $report
    $identityTraceInitialized = $true
    $diagnostic = Invoke-MsixCandidate $module @{ Mode = 'Diagnose' }
    [void](Add-MsixStep $report 'Initial preflight' $diagnostic)
    $identity = $diagnostic.Diagnostics.Desktop
    if ($identity.Kind -cne 'Msix' -or -not $identity.Reliable -or
        $identity.PackageFamily -cne 'OpenAI.Codex_2p2nqsd0c76g0' -or
        [version]$identity.Version -lt [version]'26.1029.7803.0') { throw 'SupportedOfficialMsixRequired' }
    $report.Desktop = $identity
    Assert-MsixClosed $module $identity.Aumid
    [void][IO.Directory]::CreateDirectory($context.DefaultHome)
    $serverLog = Join-Path $OutputDirectory 'synthetic-requests.jsonl'
    $server = Start-Process python -ArgumentList @(
        (Join-Path $PSScriptRoot 'synthetic-msix-provider.py'), $serverLog
    ) -WindowStyle Hidden -PassThru
    $fixture = @'
model = "synthetic-model"
model_provider = "synthetic"

[model_providers.synthetic]
name = "Isolated acceptance fixture"
base_url = "http://127.0.0.1:47861/v1"
wire_api = "responses"
requires_openai_auth = false
'@
    [IO.File]::WriteAllText($configPath, $fixture, [Text.UTF8Encoding]::new($false))
    $fixtureHash = (Get-FileHash -LiteralPath $configPath -Algorithm SHA256).Hash
    $report.FixtureSha256 = $fixtureHash
    $recovery = New-MsixReceipt $module $context
    $report.RestoreStatus = 'Required'
    $report.RecoveryRunId = $recovery.Data.RunId
    $result = Invoke-MsixMutation $module $recovery @{ Mode = 'Init'; NonInteractive = $true; DesktopAppId = $identity.Aumid }
    [void](Add-MsixStep $report 'Save synthetic provider' $result)
    if (-not $result.Committed -or $result.State -ceq 'Failed') { throw 'ConfigurationCommitFailed' }
    $report.EndToEnd = 'InProgress'
    $report.Activations = [Collections.Generic.List[object]]::new()
    $nativeModel = $null
    foreach ($mode in @('GPT', 'DeepSeek', 'GPT')) {
        $configBaseline = Get-HostedConfigFingerprint $module $mode
        $started = [datetime]::UtcNow
        $arguments = @{
            Mode = $mode; DesktopAppId = $identity.Aumid; Launch = $true
            TasksStopped = $true; NonInteractive = $true; LaunchTimeoutSeconds = 90
        }
        if ($mode -ceq 'DeepSeek') {
            $result = Invoke-HostedUnknownRetry $module $recovery $arguments $report
            if ($report.ControlledUnknownRetry.InjectedActivationQueryMisses -ne 2 -or
                $report.ControlledUnknownRetry.InjectedStateMisses -ne 2) { throw 'ControlledUnknownRetryNotExercised' }
            $report.ControlledUnknownRetry.LaunchVerified = [bool]$result.LaunchVerified
        } else {
            $result = Invoke-MsixMutation $module $recovery $arguments
        }
        $step = Add-MsixStep $report "$mode real MSIX activation" $result
        $processes = @(Get-HostedProcessSnapshot $context $identity $started $report)
        $step.IndependentProcessVerified = $processes.Count -gt 0
        $activation = [ordered]@{
            Mode = $mode
            Started = $started.ToString('o')
            Processes = @($processes | Select-Object ProcessId,ExecutablePath,CreationDate,SessionId,UserSid)
        }
        $report.Activations.Add($activation)
        $readback = Invoke-MsixCandidate $module @{ Mode = 'Diagnose'; DesktopAppId = $identity.Aumid }
        [void](Add-MsixStep $report "$mode readback after activation" $readback)
        $expectedProvider = if ($mode -ceq 'GPT') { 'openai' } else { 'synthetic' }
        $activation.ConfigurationDurable = $result.Committed -and
            $readback.Diagnostics.Provider -ceq $expectedProvider -and $readback.Diagnostics.RecoveryStatus -ceq 'Clear'
        if ($mode -ceq 'DeepSeek' -and $readback.Diagnostics.Model -cne 'synthetic-model') {
            $activation.ConfigurationDurable = $false
        }
        if ($mode -ceq 'GPT') {
            if ($null -ne $nativeModel -and $nativeModel -cne $readback.Diagnostics.Model) { throw 'NativeRoundTripMismatch' }
            $nativeModel = $readback.Diagnostics.Model
        }
        if (-not $activation.ConfigurationDurable) { throw 'ConfigurationDurabilityFailed' }
        if (-not $result.ActivationAccepted -or -not $result.LaunchVerified -or -not $step.IndependentProcessVerified) {
            throw 'RealActivationNotVerified'
        }
        Close-HostedTestDesktop $module $context $identity $started $report
        $report.ManagedFileObservations.Add([ordered]@{
            AfterMode = $mode
            Files = @(Get-HostedManagedFileObservation $module $recovery)
        })
        $activation.PostExitConfiguration = Update-HostedFixtureReceipt $module $recovery $configBaseline $identity.Aumid
    }
    $report.ConfigurationDurable = $true
    $report.CredentialsPresentAfter = Test-Path -LiteralPath $authPath
    $report.RestoreStatus = Restore-MsixSelection $module $recovery $identity.Aumid
    $report.RestoredFixtureMatches = (Get-FileHash -LiteralPath $configPath -Algorithm SHA256).Hash -ceq $fixtureHash
    if (-not $report.RestoredFixtureMatches) { throw 'RestorationHashMismatch' }
    $report.RealMsixRoundTripComplete = $true
    $report.EndToEnd = 'RealMsixConfigurationRoundTripVerified'
    $report.Result = 'ConfigurationActivationAndRestorationVerified'
} catch {
    $report.ErrorType = $_.Exception.GetType().FullName
    $report.HResult = '0x{0:X8}' -f $_.Exception.HResult
    $report.FailureLine = $_.InvocationInfo.ScriptLineNumber
    $report.Blockers.Add((Get-HostedFailureCode $_))
    if ($null -ne $recovery) {
        $report.ManagedFileObservations.Add([ordered]@{
            AfterMode = 'Failure'
            Files = @(Get-HostedManagedFileObservation $module $recovery)
        })
    }
    if ($report.EndToEnd -ceq 'InProgress') { $report.EndToEnd = 'Incomplete' }
} finally {
    if ($null -ne (Get-Variable authPath -ErrorAction SilentlyContinue)) {
        $report.CredentialsPresentAfter = Test-Path -LiteralPath $authPath
    }
    if ($null -ne $recovery -and $report.RestoreStatus -cne 'Restored') {
        try {
            Close-HostedTestDesktop $module $context $identity $started $report
            $report.RestoreStatus = Restore-MsixSelection $module $recovery $identity.Aumid
        } catch {
            $code = Get-HostedFailureCode $_
            if (-not $report.Blockers.Contains($code)) { $report.Blockers.Add($code) }
        }
    }
    if ($null -ne $server -and -not $server.HasExited) {
        # Only this synthetic HTTP helper is stopped. Desktop is never force-killed.
        $server.Kill()
        $server.WaitForExit(5000) | Out-Null
    }
    $report.Finished = [DateTimeOffset]::UtcNow.ToString('o')
    $report | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $OutputDirectory 'native-msix.json') -Encoding utf8
    if ($identityTraceInitialized) { Restore-HostedIdentityQuery $module }
    if ($null -ne $module) { Remove-Module $module }
}
$global:LASTEXITCODE = 0
if ($report.Result -cne 'ConfigurationActivationAndRestorationVerified') { exit 2 }
