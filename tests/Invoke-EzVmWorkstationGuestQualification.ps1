#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Root,
    [Parameter(Mandatory = $true)][ValidatePattern('^base-[a-f0-9]{64}$')][string]$BaseId,
    [Parameter(Mandatory = $true)][string]$WorkDirectory,
    [Parameter(Mandatory = $true)][string]$ReportPath
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { throw 'Real workstation qualification requires Windows.' }
$Root = [IO.Path]::GetFullPath($Root)
$modulePath = [IO.Path]::GetFullPath((Join-Path $Root 'src/EzVm/EzVm.psm1'))
if ($null -eq (Get-Module EzVm) -or -not [string]::Equals([IO.Path]::GetFullPath((Get-Module EzVm).Path), $modulePath, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Workstation qualification requires the verified package module already loaded from its qualification root.'
}
$entry = Join-Path $Root 'workstation.ps1'
$work = Join-Path ([IO.Path]::GetFullPath($WorkDirectory)) ('workstation real tasks ' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($work)
$fixture = Join-Path $work 'committed fixture'
[void][IO.Directory]::CreateDirectory($fixture)
$emptyHooks = Join-Path $work 'empty hooks'
[void][IO.Directory]::CreateDirectory($emptyHooks)
$gitConfig = Join-Path $work 'empty git config'
[IO.File]::WriteAllText($gitConfig, '', (New-Object Text.UTF8Encoding($false)))
$checks = New-Object 'System.Collections.Generic.List[object]'
$names = New-Object 'System.Collections.Generic.List[string]'
$cleanupErrors = New-Object 'System.Collections.Generic.List[string]'
$started = [DateTime]::UtcNow
$completed = $false
$failure = ''
$revision = ''
$successReceipt = $null
$deadlineReceipt = $null

function Quote-TaskQualificationLiteral { param([string]$Value); return "'" + $Value.Replace("'", "''") + "'" }

function Invoke-TaskQualificationProcess {
    param([string]$Code, [int]$TimeoutSeconds)
    $engine = Join-Path $PSHOME $(if ($PSVersionTable.PSVersion.Major -eq 5) { 'powershell.exe' } else { 'pwsh.exe' })
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $engine
    $start.Arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('$ErrorActionPreference = ''Stop''; $ProgressPreference = ''SilentlyContinue''; ' + $Code))
    $start.WorkingDirectory = $work
    $start.UseShellExecute = $false; $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true; $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
    $start.EnvironmentVariables['POWERSHELL_TELEMETRY_OPTOUT'] = '1'
    $start.EnvironmentVariables['GIT_CONFIG_NOSYSTEM'] = '1'
    $start.EnvironmentVariables['GIT_CONFIG_GLOBAL'] = $gitConfig
    $start.EnvironmentVariables['GIT_TERMINAL_PROMPT'] = '0'
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $start
    $stdout = New-Object IO.MemoryStream
    $stderr = New-Object IO.MemoryStream
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $startedProcess = $false
    try {
        if (-not $process.Start()) { throw 'Could not start independent task qualification process.' }
        $startedProcess = $true
        $process.StandardInput.Close()
        $outBuffer = New-Object byte[] 65536; $errBuffer = New-Object byte[] 8192
        $outTask = $process.StandardOutput.BaseStream.ReadAsync($outBuffer, 0, $outBuffer.Length)
        $errTask = $process.StandardError.BaseStream.ReadAsync($errBuffer, 0, $errBuffer.Length)
        while ($null -ne $outTask -or $null -ne $errTask) {
            if ($clock.Elapsed.TotalSeconds -gt $TimeoutSeconds) { throw 'Task qualification command exceeded its independent host deadline.' }
            foreach ($kind in @('out', 'err')) {
                $task = if ($kind -ceq 'out') { $outTask } else { $errTask }
                if ($null -eq $task -or -not $task.IsCompleted) { continue }
                $count = $task.GetAwaiter().GetResult()
                $buffer = $outBuffer; $destination = $stdout
                if ($kind -ceq 'err') { $buffer = $errBuffer; $destination = $stderr }
                $maximum = if ($kind -ceq 'out') { 1048576 } else { 65536 }
                if ($destination.Length + $count -gt $maximum) { throw 'Task qualification command exceeded its bounded output allowance.' }
                if ($count -gt 0) { $destination.Write($buffer, 0, $count) }
                if ($kind -ceq 'out') { $outTask = if ($count -eq 0) { $null } else { $process.StandardOutput.BaseStream.ReadAsync($outBuffer, 0, $outBuffer.Length) } }
                else { $errTask = if ($count -eq 0) { $null } else { $process.StandardError.BaseStream.ReadAsync($errBuffer, 0, $errBuffer.Length) } }
            }
            if ($null -ne $outTask -or $null -ne $errTask) { Start-Sleep -Milliseconds 10 }
        }
        $remaining = [int][Math]::Max(1, $TimeoutSeconds * 1000 - $clock.ElapsedMilliseconds)
        if (-not $process.WaitForExit($remaining)) { throw 'Task qualification process did not finish within its host deadline.' }
        $encoding = New-Object Text.UTF8Encoding($false, $true)
        return [pscustomobject]@{ exitCode = $process.ExitCode; stdout = $encoding.GetString($stdout.ToArray()); stderr = $encoding.GetString($stderr.ToArray()) }
    }
    finally {
        if ($startedProcess) {
            try { if (-not $process.HasExited) { $process.Kill(); [void]$process.WaitForExit(2000) } } catch { }
        }
        $stdout.Dispose(); $stderr.Dispose(); $process.Dispose()
    }
}

function Invoke-TaskQualificationGit {
    param([string[]]$Arguments)
    $git = (Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $tokens = @('-c', ('core.hooksPath=' + $emptyHooks), '-c', 'core.fsmonitor=false', '-c', 'commit.gpgSign=false', '-c', 'credential.helper=', '-C', $fixture) + $Arguments
    $code = '& ' + (Quote-TaskQualificationLiteral $git) + ' ' + [string]::Join(' ', @($tokens | ForEach-Object { Quote-TaskQualificationLiteral $_ })) + '; exit $LASTEXITCODE'
    $result = Invoke-TaskQualificationProcess -Code $code -TimeoutSeconds 60
    if ($result.exitCode -ne 0) { throw ('Qualification Git fixture failed: ' + $result.stderr) }
    return [string]$result.stdout
}

function Invoke-TaskQualificationCli {
    param([string[]]$Arguments, [int]$TimeoutSeconds = 1800, [switch]$ExpectFailure)
    $tokens = @($Arguments) + @('-Root', $Root, '-Json')
    $code = '& ' + (Quote-TaskQualificationLiteral $entry) + ' ' + [string]::Join(' ', @($tokens | ForEach-Object { Quote-TaskQualificationLiteral $_ })) + '; exit $LASTEXITCODE'
    $result = Invoke-TaskQualificationProcess -Code $code -TimeoutSeconds $TimeoutSeconds
    try { $envelope = $result.stdout | ConvertFrom-Json -ErrorAction Stop }
    catch { throw ('Workstation CLI did not return its JSON contract: ' + $result.stderr + ' ' + $result.stdout) }
    if ($envelope.schemaVersion -ne 1 -or [int]$envelope.exitCode -ne [int]$result.exitCode) { throw 'Workstation CLI exit status differs from its JSON envelope.' }
    if ($ExpectFailure) {
        if ($result.exitCode -eq 0 -or $envelope.success) { throw 'A negative workstation control unexpectedly succeeded.' }
    } elseif ($result.exitCode -ne 0 -or -not $envelope.success) {
        throw ('Workstation CLI failed: ' + ($envelope | ConvertTo-Json -Depth 8 -Compress))
    }
    return $envelope
}

function Add-TaskQualificationCheck {
    param([string]$Name, [object]$Evidence)
    $checks.Add([pscustomobject]@{ name = $Name; status = 'PASS'; evidence = $Evidence })
    Write-Host ('EZVM_WORKSTATION_REAL_CHECK=' + $Name + '; status=PASS')
}

function Assert-TaskQualificationStopped {
    param([string]$Name, [switch]$AllowCreated)
    $state = Get-EzVmInstanceStatus -Root $Root -InstanceName $Name
    if ($state.state -cne 'STOPPED' -and -not ($AllowCreated -and $state.state -ceq 'CREATED')) {
        throw ('Task instance is not proven stopped: ' + $Name + '; state=' + $state.state)
    }
    return $state
}

function New-TaskQualificationSpec {
    param([string]$Name, [string]$Mode, [int]$WallSeconds, [string]$Artifact)
    $output = Join-Path $work ($Name + ' output')
    $spec = [ordered]@{
        schemaVersion = 1; instanceName = $Name; baseId = $BaseId; repository = $fixture; revision = $revision
        argv = @('python3', 'fixture.py', $Mode, 'literal argument with spaces ; $HOME'); workingDirectory = '.'; networkPolicy = 'offline'
        vm = [ordered]@{ cpus = 2; memoryMiB = 2048; accelerator = 'tcg'; readyTimeoutSeconds = 900; stopTimeoutSeconds = 120 }
        limits = [ordered]@{ wallSeconds = $WallSeconds; memoryMiB = 512; processes = 32; outputBytes = 65536; inputBytes = 1048576; artifactBytes = 1048576; fileBytes = 524288; cpuPercent = 100 }
        artifacts = @($Artifact); outputDirectory = $output
    }
    $path = Join-Path $work ($Name + '.json')
    [IO.File]::WriteAllText($path, ($spec | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding($false)))
    return [pscustomobject]@{ path = $path; output = $output }
}

try {
    # This fixture is committed locally; no remote checkout, hooks, filters,
    # credentials, model or agent is invoked. Only the guest executes fixture.py.
    $python = @'
import errno
import json
import os
import pwd
from pathlib import Path
import resource
import socket
import subprocess
import sys
import time

assert sys.argv[2] == "literal argument with spaces ; $HOME"
group = next(line.split("::", 1)[1] for line in Path("/proc/self/cgroup").read_text().splitlines() if line.startswith("0::"))
assert group.startswith("/system.slice/ezvm-workstation-") and group.endswith(".service")
cgroup = Path("/sys/fs/cgroup") / group.lstrip("/")
if sys.argv[1] == "facts":
    coder_uid = pwd.getpwnam("coder").pw_uid
    def cannot_append(path):
        try:
            with open(path, "a", encoding="utf-8"):
                pass
        except OSError as error:
            if error.errno in (errno.EACCES, errno.EPERM, errno.ENOENT, errno.EROFS):
                return True
            raise
        return False
    home_denied = cannot_append("/home/coder/.bashrc")
    visible_peers = []
    for peer in Path("/proc").iterdir():
        if not peer.name.isdigit():
            continue
        try:
            if peer.stat().st_uid == coder_uid:
                visible_peers.append(peer.name)
        except (PermissionError, FileNotFoundError):
            pass
    peer_denied = all(cannot_append("/proc/" + pid + "/root/home/coder/.bashrc") for pid in visible_peers)
    status = dict(line.split(":", 1) for line in Path("/proc/self/status").read_text().splitlines() if ":" in line)
    denied = subprocess.run(["sudo", "-n", "--", "true"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3).returncode
    interfaces = sorted(name for _, name in socket.if_nameindex())
    memory = int((cgroup / "memory.max").read_text().strip())
    processes = int((cgroup / "pids.max").read_text().strip())
    quota, period = (cgroup / "cpu.max").read_text().split()
    facts = {"schemaVersion": 1, "euid": os.geteuid(), "coderUid": coder_uid, "coderHomeWriteDenied": home_denied,
             "visibleCoderPeers": len(visible_peers), "coderPeerRootWriteDenied": peer_denied, "sudoExitCode": denied, "interfaces": interfaces,
             "noNewPrivileges": int(status["NoNewPrivs"].strip()), "capabilitiesEffective": status["CapEff"].strip(),
             "memoryMax": memory, "processesMax": processes, "cpuQuota": int(quota), "cpuPeriod": int(period),
             "fileBytesMax": resource.getrlimit(resource.RLIMIT_FSIZE)[0], "argument": sys.argv[2], "cgroup": group}
    assert facts["euid"] != 0 and facts["euid"] != coder_uid and home_denied and peer_denied
    assert denied != 0 and interfaces == ["lo"]
    assert facts["noNewPrivileges"] == 1 and int(facts["capabilitiesEffective"], 16) == 0
    assert memory == 512 * 1024 * 1024 and processes == 32 and int(quota) == int(period)
    assert facts["fileBytesMax"] == 524288
    Path("result.json").write_text(json.dumps(facts, sort_keys=True) + "\n", encoding="utf-8")
    print("EZVM_WORKSTATION_FIXTURE_COMPLETE")
elif sys.argv[1] == "deadline":
    child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(600)"], stdin=subprocess.DEVNULL)
    Path("started.json").write_text(json.dumps({"schemaVersion": 1, "parentPid": os.getpid(), "childPid": child.pid, "cgroup": group}) + "\n", encoding="utf-8")
    while True:
        time.sleep(1)
else:
    raise RuntimeError("Unknown explicit fixture mode")
'@
    [IO.File]::WriteAllText((Join-Path $fixture 'fixture.py'), $python, (New-Object Text.UTF8Encoding($false)))
    $null = Invoke-TaskQualificationGit @('init', '--quiet', '--template=', '--initial-branch=qualification')
    $null = Invoke-TaskQualificationGit @('add', '--', 'fixture.py')
    $null = Invoke-TaskQualificationGit @('-c', 'user.name=EZVM qualification', '-c', 'user.email=ezvm-qualification@example.invalid', 'commit', '--quiet', '--no-gpg-sign', '-m', 'Explicit guest qualification fixture')
    $revision = (Invoke-TaskQualificationGit @('rev-parse', 'HEAD')).Trim()
    if ($revision -cnotmatch '^[a-f0-9]{40}$') { throw 'Fixture did not produce an exact Git commit.' }
    $tag = [Guid]::NewGuid().ToString('N').Substring(0, 12)
    $successName = 'workstation-facts-' + $tag; $names.Add($successName)
    $successSpec = New-TaskQualificationSpec -Name $successName -Mode facts -WallSeconds 60 -Artifact result.json
    $plan = Invoke-TaskQualificationCli -Arguments @('plan', '-Spec', $successSpec.path) -TimeoutSeconds 90
    if ($plan.data.sourceCommit -cne $revision -or $plan.data.sourceFileCount -ne 1 -or $plan.data.taskNetwork -cne 'offline') { throw 'Plan did not freeze the intended regular-file Git snapshot and offline task policy.' }
    if ((Get-EzVmInstanceStatus -Root $Root -InstanceName $successName).state -cne 'ABSENT') { throw 'Planning launched or created an instance.' }
    Add-TaskQualificationCheck 'plan-freezes-commit-without-guest' @{ sourceCommit = $revision; sourceFiles = 1 }

    $run = Invoke-TaskQualificationCli -Arguments @('run', '-Spec', $successSpec.path)
    if ($run.data.state -cne 'stopped' -or -not $run.data.collected -or $run.data.outcome -cne 'succeeded' -or $run.data.taskExitCode -ne 0 -or $run.data.resetPerformed) { throw 'Successful bounded task did not collect artifacts and stop while retaining its overlay.' }
    $null = Assert-TaskQualificationStopped -Name $successName
    $successReceiptPath = Join-Path $successSpec.output 'receipt.json'
    $successReceipt = Get-Content -LiteralPath $successReceiptPath -Raw | ConvertFrom-Json
    $artifactPath = Join-Path $successSpec.output 'files/result.json'
    $facts = Get-Content -LiteralPath $artifactPath -Raw | ConvertFrom-Json
    $digest = Get-EzVmFileDigest -Path $artifactPath -Algorithm SHA256
    $recorded = @($successReceipt.artifactFiles | Where-Object { $_.path -ceq 'result.json' })
    $journalPath = Join-Path (Join-Path (Join-Path $Root 'runtime/workstation') $run.data.runId) 'journal.json'
    $journal = Get-Content -LiteralPath $journalPath -Raw | ConvertFrom-Json
    if (-not $successReceipt.cleanupVerified -or $successReceipt.runId -cne $run.data.runId -or
        $successReceipt.sourceCommit -cne $revision -or $successReceipt.inputSha256 -cne $journal.inputSha256 -or
        $recorded.Count -ne 1 -or $recorded[0].sha256 -cne $digest -or [long]$recorded[0].bytes -ne (Get-Item -LiteralPath $artifactPath).Length) {
        throw 'Collected artifact or receipt does not bind this exact input/run/content.'
    }
    if ($facts.euid -eq 0 -or $facts.euid -eq $facts.coderUid -or -not $facts.coderHomeWriteDenied -or -not $facts.coderPeerRootWriteDenied -or $facts.sudoExitCode -eq 0 -or @($facts.interfaces).Count -ne 1 -or $facts.interfaces[0] -cne 'lo' -or
        $facts.noNewPrivileges -ne 1 -or [Convert]::ToInt64($facts.capabilitiesEffective, 16) -ne 0 -or
        $facts.memoryMax -ne 536870912 -or $facts.processesMax -ne 32 -or $facts.cpuQuota -ne $facts.cpuPeriod -or
        $facts.fileBytesMax -ne 524288 -or $facts.argument -cne 'literal argument with spaces ; $HOME') {
        throw 'Real guest privilege, network, argument or resource evidence failed.'
    }
    Add-TaskQualificationCheck 'real-task-isolation-and-resource-ceilings' $facts
    Add-TaskQualificationCheck 'exact-input-and-artifact-digest' @{ runId = $run.data.runId; sourceCommit = $revision; inputSha256 = $journal.inputSha256; artifactSha256 = $digest }
    $receiptDigest = Get-EzVmFileDigest -Path $successReceiptPath -Algorithm SHA256
    $beforeGeneration = (Get-EzVmInstanceIntent -Root $Root -InstanceName $successName).identityGeneration
    $recovered = Invoke-TaskQualificationCli -Arguments @('recover', '-RunId', $run.data.runId) -TimeoutSeconds 180
    if ($recovered.data.runId -cne $run.data.runId -or -not $recovered.data.collected -or $recovered.data.outcome -cne 'succeeded' -or
        (Get-EzVmFileDigest -Path $successReceiptPath -Algorithm SHA256) -cne $receiptDigest -or
        (Get-EzVmFileDigest -Path $artifactPath -Algorithm SHA256) -cne $digest -or
        (Get-EzVmInstanceIntent -Root $Root -InstanceName $successName).identityGeneration -cne $beforeGeneration) { throw 'Recover replayed or changed a completed task or its artifacts.' }
    $null = Assert-TaskQualificationStopped -Name $successName
    Add-TaskQualificationCheck 'completed-recovery-preserves-evidence-without-replay' @{ runId = $run.data.runId; receiptSha256 = $receiptDigest }

    $refusedReset = Invoke-TaskQualificationCli -Arguments @('reset', '-RunId', $run.data.runId) -TimeoutSeconds 60 -ExpectFailure
    if ($null -eq $refusedReset.error -or $refusedReset.error.message -notmatch 'DiscardWorkspace' -or
        (Get-EzVmInstanceIntent -Root $Root -InstanceName $successName).identityGeneration -cne $beforeGeneration) { throw 'Reset did not preserve workspace without explicit discard consent.' }
    $reset = Invoke-TaskQualificationCli -Arguments @('reset', '-RunId', $run.data.runId, '-DiscardWorkspace') -TimeoutSeconds 180
    $replacement = Get-EzVmInstanceIntent -Root $Root -InstanceName $successName
    if (-not $reset.data.resetPerformed -or $replacement.identityGeneration -ceq $beforeGeneration -or $reset.data.newIdentityGeneration -cne $replacement.identityGeneration) { throw 'Explicit reset did not rotate the VM identity.' }
    $replacementBefore = $replacement | ConvertTo-Json -Depth 12 -Compress
    $replacementState = (Assert-TaskQualificationStopped -Name $successName -AllowCreated).state
    $staleRetire = Invoke-TaskQualificationCli -Arguments @('retire', '-RunId', $run.data.runId) -TimeoutSeconds 60 -ExpectFailure
    if ($null -eq $staleRetire.error -or $staleRetire.error.message -notmatch 'identity generation|different identity' -or
        ((Get-EzVmInstanceIntent -Root $Root -InstanceName $successName) | ConvertTo-Json -Depth 12 -Compress) -cne $replacementBefore -or
        (Assert-TaskQualificationStopped -Name $successName -AllowCreated).state -cne $replacementState -or
        (Get-EzVmFileDigest -Path $artifactPath -Algorithm SHA256) -cne $digest) { throw 'Stale retirement changed the replacement VM or collected evidence.' }
    Add-TaskQualificationCheck 'explicit-reset-and-stale-generation-refusal' @{ previousGeneration = $beforeGeneration; replacementGeneration = $replacement.identityGeneration; replacementState = $replacementState; artifactSha256 = $digest }

    $deadlineName = 'workstation-deadline-' + $tag; $names.Add($deadlineName)
    $deadlineSpec = New-TaskQualificationSpec -Name $deadlineName -Mode deadline -WallSeconds 10 -Artifact started.json
    $timed = Invoke-TaskQualificationCli -Arguments @('run', '-Spec', $deadlineSpec.path) -ExpectFailure
    if ($null -eq $timed.data -or $timed.data.state -cne 'stopped' -or -not $timed.data.collected -or
        $timed.data.outcome -cne 'failed' -or $timed.data.taskExitCode -eq 0) { throw 'Task deadline did not produce a collected failure with graceful VM stop.' }
    $null = Assert-TaskQualificationStopped -Name $deadlineName
    $deadlineReceipt = Get-Content -LiteralPath (Join-Path $deadlineSpec.output 'receipt.json') -Raw | ConvertFrom-Json
    $childPath = Join-Path $deadlineSpec.output 'files/started.json'
    $child = Get-Content -LiteralPath $childPath -Raw | ConvertFrom-Json
    $childMetadata = @($deadlineReceipt.artifactFiles | Where-Object { $_.path -ceq 'started.json' })
    if (-not $deadlineReceipt.cleanupVerified -or -not $deadlineReceipt.service.cleanupVerified -or
        @('inactive', 'failed') -cnotcontains $deadlineReceipt.service.ActiveState -or
        $deadlineReceipt.service.Result -cne 'timeout' -or $deadlineReceipt.exitCode -eq 0 -or
        $deadlineReceipt.elapsedSeconds -lt 8 -or $deadlineReceipt.elapsedSeconds -gt 45 -or
        $deadlineReceipt.sourceCommit -cne $revision -or $deadlineReceipt.runId -cne $timed.data.runId -or
        $child.childPid -le 1 -or $child.parentPid -le 1 -or $child.childPid -eq $child.parentPid -or
        $childMetadata.Count -ne 1 -or $childMetadata[0].sha256 -cne (Get-EzVmFileDigest -Path $childPath -Algorithm SHA256)) {
        throw 'Deadline evidence does not prove a spawned descendant, bounded failure, stopped service and empty task cgroup.'
    }
    Add-TaskQualificationCheck 'deadline-kills-descendants-and-collects-failure' @{ runId = $timed.data.runId; wallSeconds = 10; elapsedSeconds = $deadlineReceipt.elapsedSeconds; service = $deadlineReceipt.service; child = $child }
    $completed = $true
}
catch {
    $failure = $_.Exception.Message
    Write-Host ('EZVM_WORKSTATION_REAL_FAILURE=' + $failure)
    throw
}
finally {
    # Every name belongs to this fresh qualification root. Retire follows the
    # recorded run generation and never replays a task or force-kills QEMU.
    $stateRoot = Join-Path $Root 'runtime/workstation'
    foreach ($name in @($names.ToArray())) {
        try {
            $status = Get-EzVmInstanceStatus -Root $Root -InstanceName $name
            if (@('ABSENT', 'CREATED', 'STOPPED') -ccontains $status.state) { continue }
            foreach ($journalFile in @(Get-ChildItem -LiteralPath $stateRoot -Filter journal.json -File -Recurse -ErrorAction SilentlyContinue)) {
                $record = Get-Content -LiteralPath $journalFile.FullName -Raw | ConvertFrom-Json
                if ($record.instanceName -ceq $name) {
                    $null = Invoke-TaskQualificationCli -Arguments @('retire', '-RunId', $record.runId) -TimeoutSeconds 180
                    break
                }
            }
            $null = Assert-TaskQualificationStopped -Name $name
        }
        catch { $cleanupErrors.Add($name + ': ' + $_.Exception.Message); Write-Host ('EZVM_WORKSTATION_GRACEFUL_CLEANUP_ERROR=' + $cleanupErrors[$cleanupErrors.Count - 1]) }
    }
    $receipt = [pscustomobject][ordered]@{
        schemaVersion = 1; status = $(if ($completed -and $cleanupErrors.Count -eq 0) { 'PASS' } else { 'FAIL' })
        hostPlatform = [Environment]::OSVersion.Platform.ToString(); powerShellVersion = $PSVersionTable.PSVersion.ToString()
        accelerator = 'tcg'; whpxExecution = 'SKIP'; preparedBaseId = $BaseId; fixtureCommit = $revision
        startedAtUtc = $started.ToString('o'); completedAtUtc = [DateTime]::UtcNow.ToString('o')
        checks = @($checks.ToArray()); successfulTaskReceipt = $successReceipt; deadlineTaskReceipt = $deadlineReceipt
        evidenceDirectory = $work; cleanupErrors = @($cleanupErrors.ToArray()); failure = $failure
    }
    $bytes = (New-Object Text.UTF8Encoding($false)).GetBytes(($receipt | ConvertTo-Json -Depth 16))
    $stream = [IO.File]::Open([IO.Path]::GetFullPath($ReportPath), [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
    Write-Host ('EZVM_WORKSTATION_REAL_EVIDENCE=' + $ReportPath)
}
if (-not $completed -or $cleanupErrors.Count -gt 0) { throw 'Workstation qualification did not complete with verified graceful cleanup.' }
Write-Host ('EZVM_WORKSTATION_REAL_COMPLETE=PASS; checks=' + $checks.Count + '; fixtureCommit=' + $revision)
return $receipt
