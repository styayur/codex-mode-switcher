#requires -Version 5.1
<#
.SYNOPSIS
Record visible control labels in one owned disposable-runner window.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][int]$ProcessId,
    [Parameter(Mandatory)][long]$WindowHandle,
    [Parameter(Mandatory)][string]$OutputPath
)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -cne 'true' -or $env:RUNNER_ENVIRONMENT -cne 'github-hosted') {
    throw 'DisposableHostedRunnerRequired'
}
$report = [ordered]@{ ProcessId = $ProcessId; Result = 'NotObserved'; Controls = @() }
try {
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        $window = [Windows.Automation.AutomationElement]::FromHandle([IntPtr]$WindowHandle)
        if ($window.Current.ProcessId -ne $ProcessId) { throw 'WindowIdentityMismatch' }
        $elements = $window.FindAll(
            [Windows.Automation.TreeScope]::Descendants,
            [Windows.Automation.Condition]::TrueCondition)
        $controls = @($elements | Where-Object {
            -not $_.Current.IsOffscreen -and -not $_.Current.IsPassword -and
            $_.Current.ControlType.ProgrammaticName -in @('ControlType.Button', 'ControlType.Text', 'ControlType.Hyperlink')
        } | ForEach-Object {
            [ordered]@{ Type = $_.Current.ControlType.ProgrammaticName; Name = $_.Current.Name }
        })
        $content = @($controls | Where-Object { $_.Name -notin @('Minimize', 'Maximize', 'Restore', 'Close') })
        if ($content.Count) { break }
        Start-Sleep -Seconds 2
    } while ($timer.Elapsed.TotalSeconds -lt 60)
    $report.Controls = $controls
    $report.Result = if ($controls.Count) { 'ControlsObserved' } else { 'NoAccessibleLabelsWithinTimeout' }
    $report.ElapsedSeconds = $timer.Elapsed.TotalSeconds
} catch {
    $report.Result = 'WindowObservationFailed'
    $report.ErrorType = $_.Exception.GetType().FullName
}
$report | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $OutputPath -Encoding utf8
