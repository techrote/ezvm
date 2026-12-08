# Explicit one-shot workspaces. Importing this file and producing a plan never
# start a VM, model, coding agent, scheduler, account flow or remote service.
function Assert-EzVmWorkstationRelativePath {
    param([AllowNull()][object]$Value, [switch]$AllowDot)
    if ($AllowDot -and $Value -ceq '.') { return }
    if ($Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Value) -or $Value.Length -gt 240 -or
        $Value.StartsWith('/') -or $Value.Contains('\') -or $Value -match '[\x00-\x1f]') {
        throw 'Workspace paths require bounded relative forward-slash spelling.'
    }
    foreach ($part in $Value.Split('/')) {
        if ($part -in @('', '.', '..') -or $part -ieq '.git' -or $part -match '[. ]$|[:<>"|?*]' -or
            $part -match '^(?i:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\..*)?$') {
            throw 'Unsafe or nonportable workspace path component.'
        }
    }
}

function Assert-EzVmWorkstationSpec {
    param([Parameter(Mandatory = $true)][object]$Spec)
    Assert-EzVmRuntimeFields -Value $Spec -Expected @('schemaVersion', 'instanceName', 'baseId', 'repository', 'revision', 'argv', 'workingDirectory', 'networkPolicy', 'vm', 'limits', 'artifacts', 'outputDirectory') -Description 'Workstation specification'
    Assert-EzVmRuntimeInteger $Spec.schemaVersion 'Workstation schemaVersion' 1 1
    Assert-EzVmStorageInstanceName -Name $Spec.instanceName
    if ($Spec.baseId -isnot [string] -or ($Spec.baseId -ne '' -and $Spec.baseId -cnotmatch '^base-[a-f0-9]{64}$')) { throw 'baseId must be empty for clean prepared-base selection or an exact managed base ID.' }
    foreach ($name in @('repository', 'outputDirectory')) {
        if ($Spec.$name -isnot [string] -or [string]::IsNullOrWhiteSpace($Spec.$name)) { throw "$name must be an explicit local path." }
    }
    if ($Spec.revision -isnot [string] -or $Spec.revision -cnotmatch '^([a-f0-9]{40}|[a-f0-9]{64})$') {
        throw 'revision must be a full lowercase Git commit ID. Resolve the intended commit with git rev-parse HEAD and review the plan.'
    }
    if ($Spec.argv -isnot [array] -or $Spec.argv.Count -lt 1 -or $Spec.argv.Count -gt 128 -or [string]::IsNullOrEmpty($Spec.argv[0])) { throw 'argv must be an explicit nonempty array of command tokens.' }
    foreach ($argument in $Spec.argv) {
        if ($argument -isnot [string] -or $argument.Length -gt 8192 -or $argument.Contains([string][char]0)) { throw 'Each argv token must be a bounded string without NUL.' }
        Assert-EzVmCredentialFreeText -Text $argument -Description 'Task argument'
    }
    Assert-EzVmWorkstationRelativePath -Value $Spec.workingDirectory -AllowDot
    if (@('offline', 'nat') -cnotcontains $Spec.networkPolicy) { throw 'Choose the task networkPolicy explicitly: offline or nat.' }
    Assert-EzVmRuntimeFields -Value $Spec.vm -Expected @('cpus', 'memoryMiB', 'accelerator', 'readyTimeoutSeconds', 'stopTimeoutSeconds') -Description 'Task VM configuration'
    Assert-EzVmRuntimeInteger $Spec.vm.cpus 'Task VM CPUs' 1 16
    Assert-EzVmRuntimeInteger $Spec.vm.memoryMiB 'Task VM memory' 512 65536
    Assert-EzVmRuntimeInteger $Spec.vm.readyTimeoutSeconds 'Task VM readiness budget' 1 3600
    Assert-EzVmRuntimeInteger $Spec.vm.stopTimeoutSeconds 'Task VM stop budget' 1 3600
    if (@('whpx', 'tcg') -cnotcontains $Spec.vm.accelerator) { throw 'VM accelerator must be explicit whpx or diagnostic tcg.' }
    $ranges = [ordered]@{
        wallSeconds = @(1, 3500); memoryMiB = @(128, 32768); processes = @(4, 512)
        outputBytes = @(1024, 8388608); inputBytes = @(1024, 268435456)
        artifactBytes = @(1024, 134217728); fileBytes = @(1024, 134217728); cpuPercent = @(1, 1600)
    }
    Assert-EzVmRuntimeFields -Value $Spec.limits -Expected ([string[]]@($ranges.Keys)) -Description 'Task limits'
    foreach ($key in $ranges.Keys) { Assert-EzVmRuntimeInteger $Spec.limits.$key "Task $key" $ranges[$key][0] $ranges[$key][1] }
    if ([int]$Spec.limits.memoryMiB -gt [int]$Spec.vm.memoryMiB - 256) { throw 'Leave at least 256 MiB of guest RAM outside the task memory limit for SSH and the control plane.' }
    if ([int]$Spec.limits.cpuPercent -gt [int]$Spec.vm.cpus * 100) { throw 'Task cpuPercent exceeds its VM CPU allocation.' }
    if ($Spec.artifacts -isnot [array] -or $Spec.artifacts.Count -gt 32) { throw 'artifacts must contain at most 32 explicit relative filenames.' }
    $seen = @{}
    foreach ($name in $Spec.artifacts) {
        Assert-EzVmWorkstationRelativePath -Value $name
        if ($seen.ContainsKey($name)) { throw 'Duplicate or case-colliding artifact path.' }
        $seen[$name] = $true
    }
}

function Invoke-EzVmWorkstationProcess {
    param([Parameter(Mandatory = $true)][string]$FilePath, [string[]]$ArgumentList,
        [string]$Destination = '', [ValidateRange(1, 536870912)][long]$MaximumBytes = 131072,
        [ValidateRange(1, 3600)][int]$TimeoutSeconds = 120,
        [hashtable]$Environment, [switch]$ClearGitEnvironment)
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $FilePath
    $start.UseShellExecute = $false; $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true; $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
    if ($null -ne $start.PSObject.Properties['ArgumentList']) {
        foreach ($token in $ArgumentList) { $start.ArgumentList.Add($token) }
    } else {
        $start.Arguments = [string]::Join(' ', @($ArgumentList | ForEach-Object { ConvertTo-EzVmWindowsArgument $_ }))
    }
    if ($ClearGitEnvironment) {
        foreach ($key in @($start.EnvironmentVariables.Keys)) {
            if ([string]$key -like 'GIT_*') { $start.EnvironmentVariables.Remove([string]$key) }
        }
    }
    if ($null -ne $Environment) {
        foreach ($key in $Environment.Keys) { $start.EnvironmentVariables[[string]$key] = [string]$Environment[$key] }
    }
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $start
    $output = if ([string]::IsNullOrEmpty($Destination)) { New-Object IO.MemoryStream } else {
        $full = Assert-EzVmSafePath -Path $Destination -Description 'Bounded process output'
        [IO.File]::Open($full, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    }
    $errorBytes = New-Object IO.MemoryStream
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $total = [long]0; $observed = [long]0
    $started = $false
    try {
        if (-not $process.Start()) { throw 'Could not start bounded workstation transport.' }
        $started = $true
        $process.StandardInput.Close()
        $outBuffer = New-Object byte[] 65536
        $errBuffer = New-Object byte[] 8192
        $outTask = $process.StandardOutput.BaseStream.ReadAsync($outBuffer, 0, $outBuffer.Length)
        $errTask = $process.StandardError.BaseStream.ReadAsync($errBuffer, 0, $errBuffer.Length)
        while ($null -ne $outTask -or $null -ne $errTask) {
            if ($clock.Elapsed.TotalSeconds -gt $TimeoutSeconds) { throw 'Workstation transport exceeded its independent deadline.' }
            if ($null -ne $outTask -and $outTask.IsCompleted) {
                $count = $outTask.GetAwaiter().GetResult()
                if ($count -eq 0) { $outTask = $null } else {
                    if ($observed + $count -gt $MaximumBytes) { throw 'Workstation transport exceeded the host byte cap; excess data was not written.' }
                    $output.Write($outBuffer, 0, $count); $total += $count; $observed += $count
                    $outTask = $process.StandardOutput.BaseStream.ReadAsync($outBuffer, 0, $outBuffer.Length)
                }
            }
            if ($null -ne $errTask -and $errTask.IsCompleted) {
                $count = $errTask.GetAwaiter().GetResult()
                if ($count -eq 0) { $errTask = $null } else {
                    if ($observed + $count -gt $MaximumBytes) { throw 'Workstation transport exceeded the shared host byte cap on stderr.' }
                    $observed += $count
                    $keep = [int][Math]::Min($count, 8192 - $errorBytes.Length)
                    if ($keep -gt 0) { $errorBytes.Write($errBuffer, 0, $keep) }
                    $errTask = $process.StandardError.BaseStream.ReadAsync($errBuffer, 0, $errBuffer.Length)
                }
            }
            if ($null -ne $outTask -or $null -ne $errTask) { Start-Sleep -Milliseconds 10 }
        }
        $remaining = [int][Math]::Max(1, $TimeoutSeconds * 1000 - $clock.ElapsedMilliseconds)
        if (-not $process.WaitForExit($remaining)) { throw 'Workstation transport did not exit within its deadline.' }
        if ($process.ExitCode -ne 0) {
            throw ('Workstation transport failed: ' + (Protect-EzVmDiagnosticText ([Text.Encoding]::UTF8.GetString($errorBytes.ToArray()))))
        }
        $output.Flush()
        $text = if ([string]::IsNullOrEmpty($Destination)) { (New-Object Text.UTF8Encoding($false, $true)).GetString($output.ToArray()) } else { $null }
        return [pscustomobject]@{ bytes = $total; observedBytes = $observed; stdout = $text; exitCode = 0 }
    }
    finally {
        if ($started) {
            try { if (-not $process.HasExited) { $process.Kill(); [void]$process.WaitForExit(2000) } } catch { }
        }
        $output.Dispose(); $errorBytes.Dispose(); $process.Dispose()
    }
}

function Get-EzVmWorkstationGitArguments {
    param([string]$Repository, [string[]]$Arguments)
    # Local builtins only: no checkout, filters, hooks, pager, LFS hydration,
    # credential helper, remote access, or optional filesystem-monitor helper.
    return @('--no-pager', '--no-optional-locks', '--no-replace-objects', '--no-lazy-fetch', '-c', 'protocol.allow=never', '-c', 'core.fsmonitor=false', '-c', 'credential.helper=', '-c', 'core.hooksPath=', '-C', $Repository) + $Arguments
}

function Get-EzVmWorkstationGitEnvironment {
    $nullFile = if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) { 'NUL' } else { '/dev/null' }
    return @{ GIT_NO_REPLACE_OBJECTS = '1'; GIT_NO_LAZY_FETCH = '1'; GIT_ALLOW_PROTOCOL = '';
        GIT_TERMINAL_PROMPT = '0'; GIT_CONFIG_NOSYSTEM = '1'; GIT_CONFIG_GLOBAL = $nullFile;
        GIT_CONFIG_COUNT = '0'; GIT_ATTR_NOSYSTEM = '1' }
}

function Invoke-EzVmWorkstationGit {
    param([string]$Repository, [string[]]$Arguments)
    $git = Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $result = Invoke-EzVmWorkstationProcess -FilePath $git.Source -ArgumentList (Get-EzVmWorkstationGitArguments $Repository $Arguments) -MaximumBytes 4194304 -TimeoutSeconds 60 -ClearGitEnvironment -Environment (Get-EzVmWorkstationGitEnvironment)
    return [string]$result.stdout
}

function Get-EzVmWorkstationSourceEntries {
    param([string]$Repository, [string]$Commit, [long]$MaximumBytes)
    $tree = Invoke-EzVmWorkstationGit -Repository $Repository -Arguments @('ls-tree', '-r', '-l', '-z', '--full-tree', $Commit)
    $entries = @($tree.Split([char]0) | Where-Object { $_.Length -gt 0 })
    if ($entries.Count -gt 10000) { throw 'Source snapshot exceeds the 10,000-file limit.' }
    $seen = @{}; $bytes = [long]0
    foreach ($entry in $entries) {
        if ($entry -cnotmatch '^(100644|100755) blob ([a-f0-9]{40}|[a-f0-9]{64})\s+(\d+)\t(.+)$') { throw 'Source snapshot contains a symlink, submodule, missing object or unsupported Git tree entry.' }
        $mode = $Matches[1]; $blob = $Matches[2]; $length = [long]$Matches[3]; $name = $Matches[4]
        Assert-EzVmWorkstationRelativePath -Value $name
        if ($seen.ContainsKey($name)) { throw 'Source snapshot has a Windows case collision.' }
        $seen[$name] = $true; $bytes += $length
        if ($bytes -gt $MaximumBytes) { throw 'Source snapshot exceeds the declared inputBytes limit.' }
        [pscustomobject]@{ path = $name; bytes = $length; mode = $mode; blob = $blob }
    }
}

function Test-EzVmWorkstationInputArchive {
    param([string]$ArchivePath, [string]$Repository, [string]$Commit, [long]$MaximumBytes)
    Add-Type -AssemblyName System.IO.Compression
    $inventory = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    foreach ($item in @(Get-EzVmWorkstationSourceEntries -Repository $Repository -Commit $Commit -MaximumBytes $MaximumBytes)) { $inventory.Add($item.path, $item) }
    $stream = [IO.File]::OpenRead($ArchivePath)
    $zip = New-Object IO.Compression.ZipArchive($stream, [IO.Compression.ZipArchiveMode]::Read, $false)
    try {
        if ($zip.Entries.Count -gt 10000) { throw 'Source archive exceeds its entry-count limit.' }
        $seen = @{}; $files = 0; $total = [long]0
        foreach ($entry in $zip.Entries) {
            $directory = $entry.FullName.EndsWith('/', [StringComparison]::Ordinal)
            $name = if ($directory) { $entry.FullName.TrimEnd('/') } else { $entry.FullName }
            Assert-EzVmWorkstationRelativePath -Value $name
            if ($seen.ContainsKey($name)) { throw 'Source archive contains duplicate or case-colliding entries.' }
            $seen[$name] = $true
            $kind = ($entry.ExternalAttributes -shr 16) -band 61440
            if ($directory) {
                if (($kind -ne 0 -and $kind -ne 16384) -or $entry.Length -ne 0) { throw 'Source archive has an invalid directory.' }
                continue
            }
            if (-not $inventory.ContainsKey($name) -or ($kind -ne 0 -and $kind -ne 32768)) { throw 'Source archive contains an undeclared or nonregular file.' }
            $expected = $inventory[$name]
            if ($entry.Length -ne $expected.bytes -or ((($entry.ExternalAttributes -shr 16) -band 73) -ne 0) -ne ($expected.mode -ceq '100755')) { throw 'Source archive length or executable mode differs from the pinned Git tree.' }
            $total += $entry.Length; $files++
            if ($total -gt $MaximumBytes) { throw 'Source archive exceeds the declared inputBytes limit.' }
            $hash = if ($expected.blob.Length -eq 40) { [Security.Cryptography.SHA1]::Create() } else { [Security.Cryptography.SHA256]::Create() }
            $input = $entry.Open()
            try {
                $prefix = [Text.Encoding]::ASCII.GetBytes('blob ' + [string]$entry.Length + [char]0)
                [void]$hash.TransformBlock($prefix, 0, $prefix.Length, $null, 0)
                $buffer = New-Object byte[] 65536; $remaining = [long]$entry.Length
                while ($remaining -gt 0) {
                    $count = $input.Read($buffer, 0, [int][Math]::Min($buffer.Length, $remaining))
                    if ($count -eq 0) { throw 'Source archive is truncated.' }
                    [void]$hash.TransformBlock($buffer, 0, $count, $null, 0); $remaining -= $count
                }
                if ($input.ReadByte() -ne -1) { throw 'Source archive exceeds its declared length.' }
                [void]$hash.TransformFinalBlock((New-Object byte[] 0), 0, 0)
                $actual = ([BitConverter]::ToString($hash.Hash)).Replace('-', '').ToLowerInvariant()
                if ($actual -cne $expected.blob) { throw 'Source archive differs from its pinned Git blob; export-subst or local attributes may have transformed it.' }
            } finally { $input.Dispose(); $hash.Dispose() }
        }
        if ($files -ne $inventory.Count) { throw 'Source archive omits pinned Git files; export-ignore attributes are not supported.' }
    } finally { $zip.Dispose(); $stream.Dispose() }
    return $true
}

function Get-EzVmWorkstationPlan {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$SpecPath, [string]$Root = $script:EzVmDefaultRoot)
    $specFile = Assert-EzVmSafePath -Path $SpecPath -Description 'Workstation specification'
    $text = Read-EzVmBoundedText -Path $specFile -MaximumBytes 131072
    Assert-EzVmCredentialFreeText -Text $text -Description 'Workstation specification'
    $spec = ConvertFrom-EzVmJsonText -Text $text -SchemaVersion 1 -Description 'Workstation specification'
    Assert-EzVmWorkstationSpec -Spec $spec
    $parent = [IO.Path]::GetDirectoryName($specFile)
    $repository = Assert-EzVmSafePath -Path $(if ([IO.Path]::IsPathRooted($spec.repository)) { $spec.repository } else { Join-Path $parent $spec.repository }) -Description 'Source repository'
    $output = Assert-EzVmSafePath -Path $(if ([IO.Path]::IsPathRooted($spec.outputDirectory)) { $spec.outputDirectory } else { Join-Path $parent $spec.outputDirectory }) -Description 'Task output directory'
    if (-not [IO.Directory]::Exists($repository)) { throw 'Source repository directory is missing.' }
    if (Test-Path -LiteralPath $output) { throw 'Task output directory already exists; choose a new directory. Existing user files are never replaced.' }
    if (-not [IO.Directory]::Exists([IO.Path]::GetDirectoryName($output))) { throw 'Task output parent directory must already exist.' }
    $paths = Get-EzVmPaths -Root $Root
    if (Test-EzVmStoragePathInside -Path $repository -Directory $paths.Runtime) { throw 'Workspace input cannot be managed runtime state.' }
    if ((Test-EzVmStoragePathInside -Path $output -Directory $paths.Root) -or (Test-EzVmStoragePathInside -Path $output -Directory $repository)) {
        throw 'Task output must be outside the EZVM bundle and the input repository.'
    }
    if (Test-Path -LiteralPath (Join-Path $paths.Instances $spec.instanceName)) { throw 'This task requires a new instance name; existing workspaces are never reused implicitly.' }
    $type = (Invoke-EzVmWorkstationGit -Repository $repository -Arguments @('cat-file', '-t', [string]$spec.revision)).Trim()
    if ($type -cne 'commit') { throw 'revision must identify a commit, not a tree, blob or tag object.' }
    $entries = @(Get-EzVmWorkstationSourceEntries -Repository $repository -Commit $spec.revision -MaximumBytes ([long]$spec.limits.inputBytes))
    $bytes = [long]0
    foreach ($entry in $entries) { $bytes += $entry.bytes }
    return [pscustomobject][ordered]@{
        schemaVersion = 1; instanceName = [string]$spec.instanceName; sourceCommit = [string]$spec.revision
        repository = $repository; outputDirectory = $output; sourceFileCount = $entries.Count; sourceBytes = $bytes
        specSha256 = Get-EzVmFileDigest -Path $specFile -Algorithm SHA256; spec = $spec
        guestNetwork = 'QEMU loopback-forwarded user-mode NAT'; taskNetwork = [string]$spec.networkPolicy
        authority = 'explicit one-shot argv; no model, account, credential import, or agent enrollment'
        completionPolicy = 'collect bounded artifacts, gracefully stop, retain overlay; explicit reset only after collection'
        hostExecution = 'local Git metadata and archive builtins only; guest code executes exclusively in the guest'
    }
}

function Get-EzVmWorkstationRunPaths {
    param([string]$Root, [Parameter(Mandatory = $true)][string]$RunId)
    if ($RunId -cnotmatch '^[a-f0-9]{32}$') { throw 'RunId must contain exactly 32 lowercase hexadecimal characters.' }
    $paths = Get-EzVmPaths -Root $Root
    $directory = Join-Path (Join-Path $paths.Runtime 'workstation') $RunId
    $null = Assert-EzVmSafePath -Path $directory -Description 'Workstation run state'
    return [pscustomobject]@{ Directory = $directory; Journal = Join-Path $directory 'journal.json'; Job = Join-Path $directory 'job.json'; Input = Join-Path $directory 'input.zip'; Artifact = Join-Path $directory 'artifacts.zip'; Lock = Join-Path $paths.Locks ('workstation-' + $RunId + '.lock') }
}

function Write-EzVmWorkstationJournal {
    param([object]$Paths, [object]$Journal, [string]$Stage)
    $Journal.stage = $Stage
    Write-EzVmJson -Path $Paths.Journal -Value $Journal -SchemaVersion 1
    Set-EzVmPrivateAcl -Path $Paths.Journal
}

function Get-EzVmWorkstationJournal {
    param([string]$Root, [string]$RunId)
    $paths = Get-EzVmWorkstationRunPaths -Root $Root -RunId $RunId
    $journal = Read-EzVmJson -Path $paths.Journal -SchemaVersion 1
    if ($journal.runId -cne $RunId -or $journal.identityGeneration -cnotmatch '^[a-f0-9]{32}$') { throw 'Run journal identity is invalid; retain it for inspection.' }
    Assert-EzVmStorageInstanceName -Name $journal.instanceName
    Assert-EzVmWorkstationSpec -Spec $journal.plan.spec
    if ($journal.plan.spec.instanceName -cne $journal.instanceName -or $journal.plan.instanceName -cne $journal.instanceName -or $journal.remoteRunner -cne ('/tmp/ezvm-workstation-' + $RunId + '/runner.py')) {
        throw 'Run journal has inconsistent task target metadata.'
    }
    $intent = Get-EzVmInstanceIntent -Root $Root -InstanceName $journal.instanceName
    if ($intent.identityGeneration -cne $journal.identityGeneration -or $intent.baseId -cne $journal.baseId) {
        throw 'The named instance has a different identity generation or base. This run cannot control it.'
    }
    return $journal
}

function Get-EzVmWorkstationSshInvocation {
    param([string]$Root, [string]$InstanceName, [string[]]$Command)
    $access = Get-EzVmSshAccessState -Root $Root -InstanceName $InstanceName -RequireReady
    $tooling = Assert-EzVmOpenSshTools
    $identity = Get-EzVmControllerSshIdentity -Root $Root -Tooling $tooling
    $known = (Get-EzVmSshPaths -Root $Root -InstanceName $InstanceName).InstanceKnownHosts
    $arguments = New-EzVmSshCommandArguments -PrivateKey $identity.PrivateKey -KnownHosts $known -Port ([int]$access.sshPort) -User $access.sshUser -Batch -RemoteCommand $Command
    return [pscustomobject]@{ executable = $tooling.Ssh; arguments = $arguments }
}

function Invoke-EzVmWorkstationGuestJson {
    param([string]$Root, [string]$InstanceName, [string[]]$Command, [int]$TimeoutSeconds = 60)
    $invocation = Get-EzVmWorkstationSshInvocation -Root $Root -InstanceName $InstanceName -Command $Command
    $result = Invoke-EzVmWorkstationProcess -FilePath $invocation.executable -ArgumentList $invocation.arguments -MaximumBytes 131072 -TimeoutSeconds $TimeoutSeconds
    return ConvertFrom-EzVmJsonText -Text $result.stdout -SchemaVersion 1 -Description 'Guest workstation response'
}

function Assert-EzVmWorkstationReceipt {
    param([object]$Receipt, [object]$Journal)
    if ($Receipt.runId -cne $Journal.runId -or $Receipt.sourceCommit -cne $Journal.plan.sourceCommit -or
        $Receipt.instanceName -cne $Journal.instanceName -or $Receipt.inputSha256 -cne $Journal.inputSha256 -or
        $Receipt.cloudInstanceId -cne $Journal.cloudInstanceId -or $Receipt.jobSha256 -cne $Journal.jobSha256 -or
        $Receipt.cleanupVerified -isnot [bool] -or -not $Receipt.cleanupVerified -or
        $Receipt.networkPolicy -cne $Journal.plan.spec.networkPolicy) { throw 'Task receipt identity/cleanup proof does not match this run.' }
    if (@('succeeded', 'failed', 'artifact-failed', 'indeterminate') -cnotcontains $Receipt.outcome) { throw 'Unknown task receipt outcome.' }
    Assert-EzVmRuntimeInteger $Receipt.exitCode 'Task exit code' -255 255
    if ($Receipt.outcome -cne 'indeterminate' -and $Receipt.outputLimitExceeded -isnot [bool]) { throw 'Task output-limit proof must be Boolean.' }
    if ($Receipt.outcome -ceq 'succeeded' -and ($Receipt.exitCode -ne 0 -or $Receipt.outputLimitExceeded -cne $false)) { throw 'A success receipt requires exit code zero and no exceeded output limit.' }
    if ($Receipt.artifactFiles -isnot [array] -or $Receipt.artifactErrors -isnot [array]) { throw 'Task receipt artifact inventory must contain arrays.' }
}

function Receive-EzVmWorkstationArchive {
    param([string]$Root, [object]$Journal, [object]$Packet, [object]$Paths)
    $maximum = [long]$Journal.plan.spec.limits.artifactBytes + [long]$Journal.plan.spec.limits.outputBytes + 131072
    Assert-EzVmRuntimeInteger $Packet.archiveBytes 'Artifact archive length' 1 $maximum
    if ($Packet.archiveSha256 -cnotmatch '^[a-f0-9]{64}$' -or $Packet.runId -cne $Journal.runId -or $Packet.state -cne 'finished') { throw 'Guest artifact envelope identity is invalid.' }
    $receipt = $Packet.receipt
    Assert-EzVmWorkstationReceipt -Receipt $receipt -Journal $Journal
    $output = Assert-EzVmSafePath -Path $Journal.plan.outputDirectory -Description 'Task artifact destination'
    if (Test-Path -LiteralPath $output) { throw 'Artifact destination already exists. No previous user output will be replaced.' }
    $rootPaths = Get-EzVmPaths -Root $Root
    if ((Test-EzVmStoragePathInside -Path $output -Directory $rootPaths.Root) -or
        (Test-EzVmStoragePathInside -Path $output -Directory $Journal.plan.repository)) { throw 'Artifacts cannot publish into the EZVM bundle or input repository.' }
    if (-not [IO.Directory]::Exists([IO.Path]::GetDirectoryName($output))) { throw 'Artifact destination parent is missing.' }
    if ([IO.File]::Exists($Paths.Artifact)) {
        if ((Get-Item -LiteralPath $Paths.Artifact).Length -ne [long]$Packet.archiveBytes -or (Get-EzVmFileDigest -Path $Paths.Artifact -Algorithm SHA256) -cne $Packet.archiveSha256) {
            throw 'A previous artifact download is incomplete or mismatched. Preserve it for explicit recovery; it is not overwritten.'
        }
    } else {
        $invocation = Get-EzVmWorkstationSshInvocation -Root $Root -InstanceName $Journal.instanceName -Command @('python3', $Journal.remoteRunner, 'emit', $Journal.runId)
        $received = Invoke-EzVmWorkstationProcess -FilePath $invocation.executable -ArgumentList $invocation.arguments -Destination $Paths.Artifact -MaximumBytes ([long]$Packet.archiveBytes) -TimeoutSeconds 120
        Set-EzVmPrivateAcl -Path $Paths.Artifact
        if ($received.bytes -ne [long]$Packet.archiveBytes -or (Get-EzVmFileDigest -Path $Paths.Artifact -Algorithm SHA256) -cne $Packet.archiveSha256) { throw 'Downloaded artifact archive length/digest does not match its receipt.' }
    }
    Expand-EzVmWorkstationArchive -ArchivePath $Paths.Artifact -Destination $output -Packet $Packet -Journal $Journal
    return $output
}

function Expand-EzVmWorkstationArchive {
    param([string]$ArchivePath, [string]$Destination, [object]$Packet, [object]$Journal)
    Add-Type -AssemblyName System.IO.Compression
    $temporary = Join-Path ([IO.Path]::GetDirectoryName($Destination)) ('.ezvm-artifacts-' + $Journal.runId)
    $null = Assert-EzVmSafePath -Path $temporary -Description 'Artifact publication staging'
    if (Test-Path -LiteralPath $temporary) { throw 'Artifact staging already exists; preserve it for explicit recovery.' }
    Assert-EzVmWorkstationReceipt -Receipt $Packet.receipt -Journal $Journal
    $allowed = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    foreach ($name in @('receipt.json', 'stdout.txt', 'stderr.txt')) { $allowed.Add($name, $true) }
    $artifactTotal = [long]0
    foreach ($file in $Packet.receipt.artifactFiles) {
        Assert-EzVmWorkstationRelativePath $file.path
        if (@($Journal.plan.spec.artifacts) -cnotcontains $file.path) { throw 'Receipt includes an artifact that the task did not request.' }
        if ($file.sha256 -cnotmatch '^[a-f0-9]{64}$') { throw 'Invalid artifact file digest.' }
        Assert-EzVmRuntimeInteger $file.bytes 'Artifact file length' 0 ([long]$Journal.plan.spec.limits.fileBytes)
        $artifactTotal += [long]$file.bytes
        if ($artifactTotal -gt [long]$Journal.plan.spec.limits.artifactBytes) { throw 'Receipt artifacts exceed the shared artifact byte limit.' }
        $key = 'files/' + $file.path
        if ($allowed.ContainsKey($key)) { throw 'Duplicate artifact file metadata.' }
        $allowed[$key] = $file
    }
    if ($Packet.receipt.outcome -ceq 'succeeded' -and
        (@($Packet.receipt.artifactErrors).Count -ne 0 -or @($Packet.receipt.artifactFiles).Count -ne @($Journal.plan.spec.artifacts).Count)) {
        throw 'A success receipt must account for every requested artifact.'
    }
    $stream = [IO.File]::OpenRead($ArchivePath)
    $zip = New-Object IO.Compression.ZipArchive($stream, [IO.Compression.ZipArchiveMode]::Read, $false)
    try {
        if ($zip.Entries.Count -gt 35) { throw 'Artifact archive exceeds the entry limit.' }
        $seen = @{}; $total = [long]0; $logTotal = [long]0; $fileTotal = [long]0
        foreach ($entry in $zip.Entries) {
            Assert-EzVmWorkstationRelativePath $entry.FullName
            if ($seen.ContainsKey($entry.FullName) -or -not $allowed.ContainsKey($entry.FullName)) { throw 'Unexpected, duplicate or case-colliding archive entry.' }
            $seen[$entry.FullName] = $true
            $kind = ($entry.ExternalAttributes -shr 16) -band 61440
            if ($kind -ne 0 -and $kind -ne 32768) { throw 'Artifact archive contains a link or nonregular entry.' }
            $total += $entry.Length
            if ($entry.FullName -ceq 'stdout.txt' -or $entry.FullName -ceq 'stderr.txt') { $logTotal += $entry.Length }
            if ($entry.FullName.StartsWith('files/', [StringComparison]::Ordinal)) { $fileTotal += $entry.Length }
            if ($logTotal -gt [long]$Journal.plan.spec.limits.outputBytes -or $fileTotal -gt [long]$Journal.plan.spec.limits.artifactBytes) { throw 'Artifact archive exceeds a shared output/artifact category limit.' }
            $limit = if ($entry.FullName -ceq 'receipt.json') { 131072 } elseif ($entry.FullName.StartsWith('files/')) { [long]$Journal.plan.spec.limits.fileBytes } else { [long]$Journal.plan.spec.limits.outputBytes }
            if ($entry.Length -gt $limit -or $total -gt [long]$Packet.archiveBytes) { throw 'Artifact archive expands beyond its declared bounds.' }
        }
        foreach ($key in $allowed.Keys) { if (-not $seen.ContainsKey($key)) { throw 'Artifact archive is missing a declared file.' } }
        [void][IO.Directory]::CreateDirectory($temporary)
        Set-EzVmPrivateAcl -Path $temporary -Directory
        foreach ($entry in $zip.Entries) {
            $path = Assert-EzVmSafePath -Path (Join-Path $temporary $entry.FullName) -Description 'Artifact extraction'
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
            $input = $entry.Open()
            $output = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
            try {
                $buffer = New-Object byte[] 65536; $remaining = [long]$entry.Length
                while ($remaining -gt 0) {
                    $count = $input.Read($buffer, 0, [int][Math]::Min($buffer.Length, $remaining))
                    if ($count -eq 0) { throw 'Artifact archive is truncated.' }
                    $output.Write($buffer, 0, $count); $remaining -= $count
                }
                if ($input.ReadByte() -ne -1) { throw 'Artifact entry exceeds its declared byte length.' }
            } finally { $input.Dispose(); $output.Dispose() }
            if ($entry.FullName.StartsWith('files/')) {
                $metadata = $allowed[$entry.FullName]
                if ([long]$metadata.bytes -ne $entry.Length -or (Get-EzVmFileDigest -Path $path -Algorithm SHA256) -cne $metadata.sha256) { throw 'Artifact file length/digest mismatch.' }
            }
        }
        $storedReceipt = Read-EzVmJson -Path (Join-Path $temporary 'receipt.json') -SchemaVersion 1
        if (($storedReceipt | ConvertTo-Json -Depth 30 -Compress) -cne ($Packet.receipt | ConvertTo-Json -Depth 30 -Compress)) { throw 'Archive receipt differs from the authenticated result envelope.' }
        $null = Assert-EzVmSafePath -Path $Destination -Description 'Artifact publication'
        if (Test-Path -LiteralPath $Destination) { throw 'Artifact destination appeared during transfer; refusing replacement.' }
        [IO.Directory]::Move($temporary, $Destination)
    }
    finally { $zip.Dispose(); $stream.Dispose() }
}

function Stop-EzVmWorkstationRecordedTask {
    param([string]$Root, [object]$Paths, [object]$Journal)
    $null = Stop-EzVmInstance -Root $Root -InstanceName $Journal.instanceName -ShutdownTimeoutSeconds ([int]$Journal.plan.spec.vm.stopTimeoutSeconds) -ExpectedIdentityGeneration $Journal.identityGeneration
    Write-EzVmWorkstationJournal -Paths $Paths -Journal $Journal -Stage 'stopped'
    return [pscustomobject]@{ schemaVersion = 1; runId = $Journal.runId; instanceName = $Journal.instanceName; state = 'stopped'; success = $true; collected = $Journal.collected; outcome = $Journal.outcome; taskExitCode = $Journal.taskExitCode; outputDirectory = $Journal.plan.outputDirectory; resetPerformed = $false }
}

function Complete-EzVmWorkstationTask {
    param([string]$Root, [object]$Paths, [object]$Journal, [object]$Packet)
    if ($Packet.state -cne 'finished') {
        Write-EzVmWorkstationJournal -Paths $Paths -Journal $Journal -Stage 'reconciliation-required'
        return [pscustomobject]@{ schemaVersion = 1; runId = $Journal.runId; instanceName = $Journal.instanceName; state = $Packet.state; success = $false; redispatchAllowed = $false }
    }
    $null = Receive-EzVmWorkstationArchive -Root $Root -Journal $Journal -Packet $Packet -Paths $Paths
    $Journal.collected = $true
    $Journal.outcome = [string]$Packet.receipt.outcome
    $Journal.taskExitCode = [int]$Packet.receipt.exitCode
    Write-EzVmWorkstationJournal -Paths $Paths -Journal $Journal -Stage 'artifacts-collected'
    $null = Get-EzVmWorkstationJournal -Root $Root -RunId $Journal.runId
    $result = Stop-EzVmWorkstationRecordedTask -Root $Root -Paths $Paths -Journal $Journal
    $result.success = $Journal.outcome -ceq 'succeeded'
    return $result
}

function Invoke-EzVmWorkstationTask {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$SpecPath, [string]$Root = $script:EzVmDefaultRoot)
    $plan = Get-EzVmWorkstationPlan -SpecPath $SpecPath -Root $Root
    $runId = [Guid]::NewGuid().ToString('N')
    $paths = Get-EzVmWorkstationRunPaths -Root $Root -RunId $runId
    [void][IO.Directory]::CreateDirectory($paths.Directory)
    Set-EzVmPrivateAcl -Path $paths.Directory -Directory
    $journal = [pscustomobject][ordered]@{
        schemaVersion = 1; runId = $runId; instanceName = $plan.instanceName; stage = 'planned'; plan = $plan
        identityGeneration = ''; baseId = ''; cloudInstanceId = ''; inputSha256 = ''; jobSha256 = ''
        remoteRunner = '/tmp/ezvm-workstation-' + $runId + '/runner.py'; collected = $false; outcome = 'pending'; taskExitCode = 125
    }
    Write-EzVmWorkstationJournal -Paths $paths -Journal $journal -Stage 'planned'
    $lock = Enter-EzVmSecurityLock -Path $paths.Lock
    try {
        $git = Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1
        $archiveArguments = Get-EzVmWorkstationGitArguments -Repository $plan.repository -Arguments @('archive', '--format=zip', '-0', $plan.sourceCommit)
        $null = Invoke-EzVmWorkstationProcess -FilePath $git.Source -ArgumentList $archiveArguments -Destination $paths.Input -MaximumBytes ([long]$plan.spec.limits.inputBytes + 4194304) -TimeoutSeconds 120 -ClearGitEnvironment -Environment (Get-EzVmWorkstationGitEnvironment)
        $null = Test-EzVmWorkstationInputArchive -ArchivePath $paths.Input -Repository $plan.repository -Commit $plan.sourceCommit -MaximumBytes ([long]$plan.spec.limits.inputBytes)
        $journal.inputSha256 = Get-EzVmFileDigest -Path $paths.Input -Algorithm SHA256
        $created = New-EzVmManagedInstance -Root $Root -InstanceName $plan.instanceName -BaseId $plan.spec.baseId -Profile custom -Cpus ([int]$plan.spec.vm.cpus) -MemoryMiB ([int]$plan.spec.vm.memoryMiB)
        $journal.identityGeneration = $created.identityGeneration; $journal.baseId = $created.baseId
        Write-EzVmWorkstationJournal -Paths $paths -Journal $journal -Stage 'created'
        $null = Start-EzVmReadyInstance -Root $Root -InstanceName $plan.instanceName -Accelerator $plan.spec.vm.accelerator -ReadyTimeoutSeconds ([int]$plan.spec.vm.readyTimeoutSeconds) -ExpectedIdentityGeneration $journal.identityGeneration
        $intent = Get-EzVmInstanceIntent -Root $Root -InstanceName $plan.instanceName
        if ($intent.identityGeneration -cne $journal.identityGeneration) { throw 'Instance changed while becoming READY; retain the run for reconciliation.' }
        $journal.cloudInstanceId = Get-EzVmGuestCloudInstanceId -Intent $intent
        Write-EzVmWorkstationJournal -Paths $paths -Journal $journal -Stage 'ready'
        $remoteDirectory = '/tmp/ezvm-workstation-' + $runId
        $mkdirInvocation = Get-EzVmWorkstationSshInvocation -Root $Root -InstanceName $plan.instanceName -Command @('mkdir', '-m', '700', '--', $remoteDirectory)
        $null = Invoke-EzVmWorkstationProcess -FilePath $mkdirInvocation.executable -ArgumentList $mkdirInvocation.arguments -MaximumBytes 1024 -TimeoutSeconds 30
        $job = [pscustomobject][ordered]@{
            schemaVersion = 1; runId = $runId; instanceName = $plan.instanceName; cloudInstanceId = $journal.cloudInstanceId
            sourceCommit = $plan.sourceCommit; inputSha256 = $journal.inputSha256; inputArchiveBytes = (Get-Item -LiteralPath $paths.Input).Length
            argv = $plan.spec.argv; workingDirectory = $plan.spec.workingDirectory; networkPolicy = $plan.spec.networkPolicy
            limits = $plan.spec.limits; artifacts = $plan.spec.artifacts
        }
        Write-EzVmJson -Path $paths.Job -Value $job -SchemaVersion 1
        $runner = Join-Path (Get-EzVmPaths -Root $Root).Guest 'workstation_runner.py'
        foreach ($transfer in @(@($paths.Input, $remoteDirectory + '/input.zip'), @($paths.Job, $remoteDirectory + '/job.json'), @($runner, $journal.remoteRunner))) {
            $null = Invoke-EzVmCopyToGuest -Root $Root -InstanceName $plan.instanceName -HostPath $transfer[0] -GuestPath $transfer[1] -TimeoutSeconds 120
        }
        $prepared = Invoke-EzVmWorkstationGuestJson -Root $Root -InstanceName $plan.instanceName -Command @('python3', $journal.remoteRunner, 'prepare', ($remoteDirectory + '/input.zip'), ($remoteDirectory + '/job.json')) -TimeoutSeconds 120
        if ($prepared.runId -cne $runId -or $prepared.state -cne 'prepared' -or $prepared.inputSha256 -cne $journal.inputSha256) { throw 'Guest preparation identity mismatch.' }
        $journal.jobSha256 = [string]$prepared.jobSha256
        if ($journal.jobSha256 -cnotmatch '^[a-f0-9]{64}$') { throw 'Guest preparation omitted its canonical job digest.' }
        Write-EzVmWorkstationJournal -Paths $paths -Journal $journal -Stage 'dispatching'
        $packet = Invoke-EzVmWorkstationGuestJson -Root $Root -InstanceName $plan.instanceName -Command @('python3', $journal.remoteRunner, 'run', $runId) -TimeoutSeconds ([int]$plan.spec.limits.wallSeconds + 60)
        return Complete-EzVmWorkstationTask -Root $Root -Paths $paths -Journal $journal -Packet $packet
    }
    catch {
        $original = $_
        try { Write-EzVmWorkstationJournal -Paths $paths -Journal $journal -Stage ('held-after-' + $journal.stage) } catch { }
        throw [InvalidOperationException]::new("Workstation run $runId is held; its VM and evidence are retained. Inspect/recover this run rather than replaying the task. " + (Protect-EzVmDiagnosticText $original.Exception.Message), $original.Exception)
    }
    finally { $lock.Dispose() }
}

function Resume-EzVmWorkstationTask {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$RunId, [string]$Root = $script:EzVmDefaultRoot)
    $paths = Get-EzVmWorkstationRunPaths -Root $Root -RunId $RunId
    $lock = Enter-EzVmSecurityLock -Path $paths.Lock
    try {
        $journal = Get-EzVmWorkstationJournal -Root $Root -RunId $RunId
        if ($journal.collected) {
            $result = Stop-EzVmWorkstationRecordedTask -Root $Root -Paths $paths -Journal $journal
            $result.success = $journal.outcome -ceq 'succeeded'
            return $result
        }
        $packet = Invoke-EzVmWorkstationGuestJson -Root $Root -InstanceName $journal.instanceName -Command @('python3', $journal.remoteRunner, 'recover', $RunId) -TimeoutSeconds 120
        return Complete-EzVmWorkstationTask -Root $Root -Paths $paths -Journal $journal -Packet $packet
    }
    finally { $lock.Dispose() }
}

function Stop-EzVmWorkstationTask {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$RunId, [string]$Root = $script:EzVmDefaultRoot)
    $paths = Get-EzVmWorkstationRunPaths -Root $Root -RunId $RunId
    $lock = Enter-EzVmSecurityLock -Path $paths.Lock
    try {
        $journal = Get-EzVmWorkstationJournal -Root $Root -RunId $RunId
        return Stop-EzVmWorkstationRecordedTask -Root $Root -Paths $paths -Journal $journal
    }
    finally { $lock.Dispose() }
}

function Reset-EzVmWorkstationTask {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$RunId, [string]$Root = $script:EzVmDefaultRoot, [switch]$DiscardWorkspace)
    if (-not $DiscardWorkspace) { throw 'Reset discards the mutable VM workspace. Supply -DiscardWorkspace only after reviewing the collected artifacts.' }
    $paths = Get-EzVmWorkstationRunPaths -Root $Root -RunId $RunId
    $lock = Enter-EzVmSecurityLock -Path $paths.Lock
    try {
        $journal = Get-EzVmWorkstationJournal -Root $Root -RunId $RunId
        if (-not $journal.collected -or $journal.stage -cne 'stopped') { throw 'Workstation reset requires collected artifacts and a stopped run. Recover/retire first; uncertain data is retained.' }
        $reset = Reset-EzVmManagedInstance -Root $Root -InstanceName $journal.instanceName -ExpectedIdentityGeneration $journal.identityGeneration
        Write-EzVmWorkstationJournal -Paths $paths -Journal $journal -Stage 'reset'
        return [pscustomobject]@{ schemaVersion = 1; runId = $RunId; instanceName = $journal.instanceName; state = 'reset'; success = $true; newIdentityGeneration = $reset.identityGeneration; resetPerformed = $true }
    }
    finally { $lock.Dispose() }
}
