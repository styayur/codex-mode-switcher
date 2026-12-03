# Isolated MSIX acceptance

## Existing issue and release criteria

Issue #6 requires a real MSIX launch and provider-switching scenario. Its
acceptance criteria also require separate configuration, activation, process
identity and provider-verification results. The pre-existing
[Desktop release checklist](DESKTOP-VALIDATION.md#required-manual-acceptance-before-release)
requires a new task using the native model with ChatGPT authentication, a new
task using the selected custom provider with valid protocol/credentials, and a
return to GPT retaining the native selection.

These criteria require evidence of actual new-task provider use. They do not
specify a paid provider, a billing record, a benchmark, or a particular generated
answer. Task execution details, provider usage records or direct routing evidence
can establish the observation. A successful activation and a matching config
alone leave that observation pending. The issue and release decision must retain
that distinction when reviewing a hosted result.

## Disposable hosted Windows investigation

The temporary `test/issue-6-hosted-msix-20261203` branch carries the
`Disposable hosted MSIX qualification` workflow. It downloads the x64 MSIX
linked by OpenAI's Windows deployment guide, records its manifest and SHA-256,
and installs it on a fresh GitHub-hosted Windows runner. The package identity
must be `OpenAI.Codex_2p2nqsd0c76g0`.

`scripts/Test-HostedMsix.ps1` requires the hosted-runner environment, a clean
checkout, a positive interactive Windows session, the default user profile,
and absent test configuration and auth files. It creates a synthetic loopback
provider, exercises Init followed by GPT, DeepSeek, and GPT with real MSIX activation, verifies
path, SID, session and creation time, then waits for a window, requests the
documented Quit shortcut in the owned foreground window, and requests normal
window closure if still necessary. Normal-exit attempts retain their outcome
and classified failure code before conditional fixture restoration.
Process snapshots retry enumeration and owner-query races up to five times.
Each completed snapshot requires the exact path, SID, session and creation time,
including a native-process recheck for PID reuse. Persistent failures retain
`ProcessEnumerationUnavailable` or `ProcessOwnerUnavailable` in the report.
Native installation identity queries retain their state, reason, registered
package identity and duration so a pre-activation guard failure can be diagnosed.
The observation wrapper returns the original native result and is restored on exit.
The custom-provider activation additionally injects two failed metadata
observations before resuming native identity queries. The report labels this
controlled fault injection separately from the ordinary MSIX round trip.
Owned-window control labels and screenshots record the application state after
a bounded startup wait. Credential-entry fields and credential values are excluded.
After normal exit, the disposable hosted fixture records application-added
configuration by hash and key names. The baseline comes from the switch plan
before activation and must match the committed recovery receipt. App settings
added during startup cannot replace that baseline. It compares all selected provider, model,
auth and provider-table fields and both switcher state files before adopting the
observed config hash into its private recovery receipt. Selection or state drift
fails the run. The operator-driven script retains its strict concurrent-edit and
restoration checks.
The loopback helper records request shape
without headers or bodies. No inference task is submitted.

The result retains `ProviderLoaded=NotVerified`, `ProviderInference=NotRun`,
`MsixAcceptanceComplete=false`, and `ReleaseEligible=false`. A successful complete
configuration lifecycle records `EndToEnd=RealMsixConfigurationRoundTripVerified`
with an explicit scope. Installation, configuration, activation, normal exit,
and restoration each have their own observations.
Redirected console input is permitted for the noninteractive activation probe.
The operator-driven provider round trip still requires an interactive console.
The temporary workflow is evidence infrastructure and need not be merged.
Its optional `source_ref` input accepts a full candidate commit ID. The workflow
checks out that exact commit and records `SourceCommit` separately from
`WorkflowCommit`, allowing the merged scripts to be exercised without adding
the temporary workflow to the default branch.

`scripts/Test-CodexModeSwitcher-MSIX.ps1` records the remaining Windows acceptance
for issue #6. Run it with PowerShell 7.4+ from an authorized, idle test identity.
A clean candidate checkout and its full commit ID identify the code under test.
The default invocation performs read-only diagnosis and writes a new JSON report.

The live operation requires a separate Windows user **and** interactive session
on the same machine, or a separate Windows machine/VM. Bind both the protected
engineering session and the target test session in the isolation JSON. A target
on the protected machine is rejected if either its SID or session ID matches the
protected binding. Session zero and redirected input are rejected.

The target needs its own registered `OpenAI.Codex_2p2nqsd0c76g0` MSIX version
26.1029.7803.0 or later, an authorized ChatGPT login, and a working custom provider.
Use the target's default `%USERPROFILE%\.codex`. The script validates the profile
against the Windows SID and checks `CODEX_HOME` at process, user and machine scope.
Credentials must be provisioned by an authorized operator in that identity.
Windows sandbox execution accounts alone do not establish an interactive test
environment.

## Prepare the bindings and candidate

Create an evidence directory outside the candidate checkout. From each identity,
run diagnosis to obtain the report's `Context.MachineId`, `UserSid` and `SessionId`.
`MachineId` is a SHA-256 digest of the Windows machine GUID. Keep these local
identity records private. `IsolationConfigRequired` in this first read-only report
means that the live operation still needs a binding.

```powershell
$candidate = 'C:\work\codex-mode-switcher'
$evidence = 'C:\msix-evidence'
New-Item -ItemType Directory -Path $evidence -Force | Out-Null
$commit = git -C $candidate rev-parse HEAD
& "$candidate\scripts\Test-CodexModeSwitcher-MSIX.ps1" `
    -Checkout $candidate -ExpectedCommit $commit `
    -OutputPath "$evidence\identity.json"
```

Copy `docs/msix-isolation.example.json` into the private evidence directory.
Replace `Protected` with the protected host identity and `Target` with the
intended test identity. Recheck the target session number after a new logon.
Fill `Expected` with the authorized provider/model labels. Set the three
credential assertions to JSON `true` only after the corresponding authorization
and login checks are complete.

`EnvironmentVariableNames` accepts only credential configuration names.
The script records presence booleans at each scope. App access to the credential
must be demonstrated during the real task. A presence check cannot establish
authentication or environment inheritance through MSIX activation.

Run a second read-only invocation with `-IsolationConfigPath`. It records the
installed package, the candidate's activation/process/provider fields and any
isolation blockers. Its `EndToEnd` stays `NotRun`.

## Verify activation before provisioning provider access

An authorized isolated identity can check the installed MSIX activation without
an existing ChatGPT login or custom provider credential. Set
`Credentials.TestIdentityAuthorized=true` and keep the other credential assertions
false until they are actually satisfied. The same interactive session, SID,
machine, default-home and clean-source gates apply.

```powershell
& "$candidate\scripts\Test-CodexModeSwitcher-MSIX.ps1" `
    -Checkout $candidate -ExpectedCommit $commit `
    -IsolationConfigPath "$evidence\isolation.json" `
    -OutputPath "$evidence\activation.json" -ProbeActivation
```

The probe uses the registered package activation and verifies the resulting
executable, creation time, session and SID. It performs no configuration switch.
`ActivationVerified` describes this process observation. `EndToEnd=NotRun`,
`ProviderLoaded=NotVerified` and `MsixAcceptanceComplete=false` remain in the
report. Exit the test Desktop normally before any subsequent switch or restore.
The probe can open the app's sign-in screen. Authentication remains an authorized
operator action. `ProbeActivation`, `Run` and `RestoreRunId` are mutually exclusive.

## Perform the live round trip

Run this command **inside the bound target session** with its own interactive
console and desktop. The target Desktop must have exited normally.

```powershell
& "$candidate\scripts\Test-CodexModeSwitcher-MSIX.ps1" `
    -Checkout $candidate -ExpectedCommit $commit `
    -IsolationConfigPath "$evidence\isolation.json" `
    -OutputPath "$evidence\round-trip.json" -Run
```

The script captures the three managed files into a private recovery directory
and performs GPT → saved custom provider → GPT. It uses the registered AUMID and
the controller's ordinary launch operation. Every activation must also produce
a recent process matching the package executable, target session and target SID.
Process creation and activation timestamps are compared in UTC. Each step retains
the activation PID and sanitized provider/model diagnostic labels for review.

For each selection, start a new synthetic task. Confirm the expected
provider/model and authentication using task execution details, provider usage
records or direct request-routing evidence.
Choose the corresponding `ProviderUsage` or `DirectRouting` evidence method at
the prompt, then type the requested `VERIFIED` phrase. Finish that task and exit
the target Desktop normally before continuing. The report records the method,
operator assertion and timestamp. Retain any underlying proof locally with
credentials and personal task data removed.

The controller's `ProviderLoaded` remains `NotVerified`. The separate
`ProviderObservation` field describes the operator's observation. Successful
process discovery alone leaves acceptance incomplete.

## Restore and report failures

The script attempts restoration after the run when the target Desktop is safely
closed. It restores the exact pre-test config/provider/GPT-state bytes, including
previous file absence. Private backups and `receipt.json` remain under the test
home's `mode-switcher\acceptance\<RecoveryRunId>`. That directory grants access
to the test SID and SYSTEM. Managed configuration may already contain secrets,
so keep the entire recovery directory private.

If the target Desktop remains open, close it normally and rerun restoration in
the bound test session using the ID from the JSON report.

```powershell
& "$candidate\scripts\Test-CodexModeSwitcher-MSIX.ps1" `
    -Checkout $candidate -ExpectedCommit $commit `
    -IsolationConfigPath "$evidence\isolation.json" `
    -RestoreRunId 'REPLACE_WITH_32_CHARACTER_RECOVERY_ID' `
    -OutputPath "$evidence\restoration.json"
```

Restoration validates receipt identity, fixed backup names, file hashes, Desktop
state and pending transaction status while holding the controller lock. A newer
edit causes `RestoreConflict`. Corrupt backups cause `RestoreBackupInvalid`.
Already-restored files allow a restoration interrupted between files to resume.
An interrupted mutation whose outcome was never recorded requires local journal
review and reports `InterruptedMutationNeedsJournalReview`. Preserve the private
receipt and the candidate's transaction journals for that review.

Reports use create-new semantics. Early classified failures, cancellation and
restoration failures retain structured evidence. Choose an existing writable
parent directory and a fresh output filename outside the candidate checkout.
Failure to create the report file is reported directly to the caller.

`Pass` and `MsixAcceptanceComplete=true` require all three manually observed
provider steps and successful restoration. `ReleaseEligible` stays `false`
because this script covers MSIX acceptance only. Release and issue closure also
need the other verification recorded for the candidate. Mocked Pester tests and
read-only host observations remain separate evidence.
