function Test-InteractiveConsole {
    [Environment]::UserInteractive -and -not [Console]::IsInputRedirected
}

function Confirm-DesktopTasksStopped {
    (Read-Host 'Finish or stop relevant tasks, then exit Desktop normally. Type YES to continue, anything else to cancel') -ceq 'YES'
}

function Wait-DesktopExit($Identity, [int]$TimeoutSeconds) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        $state = Get-DesktopState $Identity
        if ($state.State -eq 'Ready') { return $state }
        if ($state.State -ne 'Running') { Write-ModeFailure 'DesktopUnknown' 'Desktop identity/state became Unknown while waiting; no switch performed.' }
        Start-Sleep -Milliseconds 250
    } while ($timer.Elapsed.TotalSeconds -lt $TimeoutSeconds)
    Write-ModeFailure 'ExitTimeout' 'Desktop did not exit within the timeout. No switch performed.'
}

function Assert-DesktopHomeBinding($Context, $Identity) {
    if ($Identity.Kind -eq 'Msix') {
        # Activation is brokered by Windows; a shell-only CODEX_HOME is not a
        # verified environment for the app. Refuse rather than edit the wrong home.
        $default = [IO.Path]::GetFullPath((Join-Path $HOME '.codex')).TrimEnd('\', '/')
        if ($Context.Home.TrimEnd('\', '/') -ine $default) {
            Write-ModeFailure 'DesktopHomeUnverified' 'MSIX activation with a custom CODEX_HOME is unverified. Use configuration-only mode or the default Desktop home.'
        }
        foreach ($scope in @('User', 'Machine')) {
            $value = [Environment]::GetEnvironmentVariable('CODEX_HOME', $scope)
            if ($value -and [IO.Path]::GetFullPath($value).TrimEnd('\', '/') -ine $default) {
                Write-ModeFailure 'DesktopHomeUnverified' 'Persistent CODEX_HOME conflicts with the verified default Desktop home.'
            }
        }
    }
}

function Request-DesktopActivation($Context, $Identity) {
    if ($Identity.Kind -eq 'Msix') {
        if (-not ('CodexMode.WindowsActivation' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'WindowsActivation.cs') }
        return [CodexMode.WindowsActivation]::Activate($Identity.Aumid)
    }
    if ($Identity.Kind -eq 'Win32') {
        $startInfo = [Diagnostics.ProcessStartInfo]::new()
        $startInfo.FileName = $Identity.ExecutablePath
        $startInfo.WorkingDirectory = Split-Path $Identity.ExecutablePath
        $startInfo.UseShellExecute = $false
        $startInfo.Environment['CODEX_HOME'] = $Context.Home
        # A visible interactive window is the explicitly requested result.
        $process = [Diagnostics.Process]::Start($startInfo)
        try { return $process.Id } finally { $process.Dispose() }
    }
    Write-ModeFailure 'DesktopUnknown' 'No validated Windows activation method is available.'
}

function Invoke-DesktopLaunch($Context, $Identity, [int]$TimeoutSeconds, [scriptblock]$BeforeActivation) {
    $before = Get-DesktopState $Identity
    if ($before.State -ne 'Ready') { Write-ModeFailure 'LaunchRace' 'Desktop state changed after commit. Configuration remains committed; no activation attempted.' }
    & $BeforeActivation
    $activationPid = 0
    try {
        $activated = Request-DesktopActivation $Context $Identity
        if ($null -ne $activated) { $activationPid = [int]$activated }
    }
    catch { Write-ModeFailure 'LaunchFailed' 'Windows activation failed. Configuration remains committed; private exception details are not logged.' }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $last = $before
    $mismatch = $false
    do {
        $evidence = Get-ActivationProcessEvidence $activationPid $Identity
        if ($evidence.State -eq 'Matched') {
            return [pscustomobject]@{
                State = 'Running'; Reliable = $true; ProcessIds = @($evidence.ProcessId); TaskActivity = 'Unknown'
                ActivationProcessId = $activationPid; ProcessVerification = 'Verified'; VerificationReason = $evidence.Reason
            }
        }
        if ($evidence.State -eq 'Mismatch') { $mismatch = $true }
        $observed = Get-DesktopState $Identity
        $last = $observed
        if ($observed.State -eq 'Running' -and $observed.Reliable) {
            return [pscustomobject]@{
                State = 'Running'; Reliable = $true; ProcessIds = @($observed.ProcessIds); TaskActivity = 'Unknown'
                ActivationProcessId = $activationPid; ProcessVerification = 'Verified'; VerificationReason = 'IdentitySnapshotMatched'
            }
        }
        if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) { break }
        Start-Sleep -Milliseconds 250
    } while ($true)
    $verification = if ($last.State -eq 'Unknown') { 'Unverified' } elseif ($mismatch) { 'Mismatch' } else { 'Unverified' }
    $detail = @{
        ActivationAccepted = $true
        ActivationProcessId = $activationPid
        ProcessVerification = $verification
        ObservedDesktopState = [string]$last.State
        ObservedDesktopReliable = [bool]($last.State -ne 'Unknown')
    }
    if ($last.State -eq 'Unknown') {
        Write-ModeFailure 'LaunchUnknown' 'Activation was accepted but Desktop identity stayed unverified until the timeout. Configuration remains committed.' $detail
    }
    if ($mismatch) {
        Write-ModeFailure 'LaunchIdentityMismatch' 'Activation returned a process whose executable does not match Desktop, and no identity-matched process appeared. Configuration remains committed.' $detail
    }
    Write-ModeFailure 'LaunchTimeout' 'Desktop process was not observed before the launch timeout. Configuration remains committed.' $detail
}
