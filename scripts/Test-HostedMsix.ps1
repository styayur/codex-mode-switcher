#requires -Version 7.4
<#
.SYNOPSIS
Qualify the real official MSIX on a fresh, disposable GitHub Windows runner.
.DESCRIPTION
Uses synthetic configuration and a loopback endpoint. No task is submitted and no
credential store is read. Provider loading and complete acceptance remain unverified.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'Test-CodexModeSwitcher-MSIX.ps1')

function Close-HostedTestDesktop($Module, $Context, $Identity) {
    $processes = @(Get-CimInstance Win32_Process -Filter "SessionId=$($Context.SessionId)" |
        Where-Object { $_.ExecutablePath -ieq $Identity.ExecutablePath })
    foreach ($item in $processes) {
        $owner = Invoke-CimMethod -InputObject $item -MethodName GetOwnerSid
        if ($owner.ReturnValue -ne 0 -or $owner.Sid -cne $Context.UserSid) { throw 'OwnedTestProcessRequired' }
        $process = Get-Process -Id $item.ProcessId -ErrorAction SilentlyContinue
        if ($null -ne $process -and $process.MainWindowHandle -ne 0) {
            # WM_CLOSE requests normal exit from this task-free disposable instance.
            [void]$process.CloseMainWindow()
        }
    }
    & $Module { param($DesktopIdentity) Wait-DesktopExit $DesktopIdentity 30 } $Identity | Out-Null
}

$report = [ordered]@{
    SchemaVersion = 1
    EvidenceType = 'HostedOfficialMsix'
    SourceCommit = $env:GITHUB_SHA
    RunId = $env:GITHUB_RUN_ID
    Started = [DateTimeOffset]::UtcNow.ToString('o')
    Result = 'Failed'
    EndToEnd = 'NotRun'
    ProviderLoaded = 'NotVerified'
    MsixAcceptanceComplete = $false
    ReleaseEligible = $false
    RestoreStatus = 'NotRequired'
    Steps = [Collections.Generic.List[object]]::new()
    Blockers = [Collections.Generic.List[string]]::new()
}
$module = $null
$recovery = $null
$identity = $null
$server = $null
try {
    if (-not $IsWindows -or $env:GITHUB_ACTIONS -cne 'true' -or $env:RUNNER_ENVIRONMENT -cne 'github-hosted') {
        throw 'DisposableHostedRunnerRequired'
    }
    $checkout = Split-Path $PSScriptRoot
    if (([string](& git -C $checkout rev-parse HEAD)) -cne $env:GITHUB_SHA -or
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
    foreach ($mode in @('Init', 'GPT')) {
        $result = Invoke-MsixMutation $module $recovery @{ Mode = $mode; NonInteractive = $true; DesktopAppId = $identity.Aumid }
        [void](Add-MsixStep $report $mode $result)
        if (-not $result.Committed -or $result.State -ceq 'Failed') { throw 'ConfigurationCommitFailed' }
    }
    $started = [datetime]::UtcNow
    $result = Invoke-MsixMutation $module $recovery @{
        Mode = 'DeepSeek'; DesktopAppId = $identity.Aumid; Launch = $true
        TasksStopped = $true; NonInteractive = $true; LaunchTimeoutSeconds = 90
    }
    $step = Add-MsixStep $report 'Restore synthetic provider and activate MSIX' $result
    $step.IndependentProcessVerified = Test-MsixProcessIsolation $context $identity $started
    $processes = @(Get-CimInstance Win32_Process -Filter "SessionId=$($context.SessionId)" |
        Where-Object { $_.ExecutablePath -ieq $identity.ExecutablePath })
    $report.Processes = @($processes | ForEach-Object {
        $owner = Invoke-CimMethod -InputObject $_ -MethodName GetOwnerSid
        [ordered]@{ ProcessId = $_.ProcessId; ExecutablePath = $_.ExecutablePath
            CreationDate = $_.CreationDate; SessionId = $_.SessionId; UserSid = $owner.Sid }
    })
    $readback = Invoke-MsixCandidate $module @{ Mode = 'Diagnose'; DesktopAppId = $identity.Aumid }
    [void](Add-MsixStep $report 'Readback after activation' $readback)
    $report.ConfigurationDurable = $result.Committed -and $readback.Diagnostics.Provider -ceq 'synthetic' -and
        $readback.Diagnostics.Model -ceq 'synthetic-model' -and $readback.Diagnostics.RecoveryStatus -ceq 'Clear'
    $report.CredentialsPresentAfter = Test-Path -LiteralPath $authPath
    if (-not $report.ConfigurationDurable) { throw 'ConfigurationDurabilityFailed' }
    if (-not $result.ActivationAccepted -or -not $result.LaunchVerified -or -not $step.IndependentProcessVerified) {
        throw 'RealActivationNotVerified'
    }
    # Allow the real UI to finish starting before requesting its normal close.
    Start-Sleep -Seconds 10
    Close-HostedTestDesktop $module $context $identity
    $report.RestoreStatus = Restore-MsixSelection $module $recovery $identity.Aumid
    $report.RestoredFixtureMatches = (Get-FileHash -LiteralPath $configPath -Algorithm SHA256).Hash -ceq $fixtureHash
    if (-not $report.RestoredFixtureMatches) { throw 'RestorationHashMismatch' }
    $report.Result = 'ConfigurationActivationAndRestorationVerified'
} catch {
    $report.ErrorType = $_.Exception.GetType().FullName
    $report.HResult = '0x{0:X8}' -f $_.Exception.HResult
    $report.Blockers.Add($(if ($_.Exception.Message -cmatch '^[A-Za-z][A-Za-z0-9]+$') {
        $_.Exception.Message
    } else { 'HostedNativeOperationFailed' }))
} finally {
    if ($null -ne $recovery -and $report.RestoreStatus -cne 'Restored') {
        try {
            Close-HostedTestDesktop $module $context $identity
            $report.RestoreStatus = Restore-MsixSelection $module $recovery $identity.Aumid
        } catch { $report.Blockers.Add('NormalExitOrConditionalRestorePending') }
    }
    if ($null -ne $server -and -not $server.HasExited) {
        # Only this synthetic HTTP helper is stopped. Desktop is never force-killed.
        $server.Kill()
        $server.WaitForExit(5000) | Out-Null
    }
    $report.Finished = [DateTimeOffset]::UtcNow.ToString('o')
    $report | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $OutputDirectory 'native-msix.json') -Encoding utf8
    if ($null -ne $module) { Remove-Module $module }
}
if ($report.Result -cne 'ConfigurationActivationAndRestorationVerified') { exit 2 }
