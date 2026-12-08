function New-EzVmWorkstationArtifactFixture {
    param([string]$Fault = '')
    $directory = New-EzVmTestDirectory 'workstation artifact boundary'
    $runId = [Guid]::NewGuid().ToString('N')
    $files = @([pscustomobject]@{ path = 'result.txt'; content = 'artifact' })
    if ($Fault -eq 'artifact-quota') { $files = @([pscustomobject]@{ path = 'one.txt'; content = 'a' * 600 }, [pscustomobject]@{ path = 'two.txt'; content = 'b' * 600 }) }
    $metadata = @()
    foreach ($file in $files) {
        $hash = [Security.Cryptography.SHA256]::Create()
        try { $digest = ([BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($file.content)))).Replace('-', '').ToLowerInvariant() } finally { $hash.Dispose() }
        if ($Fault -eq 'digest') { $digest = '0' * 64 }
        $metadata += [pscustomobject]@{ path = $file.path; bytes = $file.content.Length; sha256 = $digest }
    }
    $receipt = [pscustomobject][ordered]@{ schemaVersion = 1; runId = $runId; instanceName = 'agent.one'; inputSha256 = 'a' * 64; cloudInstanceId = 'ezvm-agent.one-0123456789ab'; jobSha256 = 'b' * 64; sourceCommit = 'c' * 40; networkPolicy = 'offline'; cleanupVerified = $true; outcome = 'succeeded'; exitCode = 0; outputLimitExceeded = $false; artifactFiles = @($metadata); artifactErrors = @() }
    $journal = [pscustomobject]@{ runId = $runId; instanceName = $receipt.instanceName; inputSha256 = $receipt.inputSha256; cloudInstanceId = $receipt.cloudInstanceId; jobSha256 = $receipt.jobSha256; plan = [pscustomobject]@{ sourceCommit = $receipt.sourceCommit; spec = [pscustomobject]@{ networkPolicy = 'offline'; artifacts = @($files | ForEach-Object { $_.path }); limits = [pscustomobject]@{ fileBytes = 2048; artifactBytes = 1024; outputBytes = 1024 } } } }
    $archive = Join-Path $directory 'artifacts.zip'
    Add-Type -AssemblyName System.IO.Compression
    $stream = [IO.File]::Open($archive, [IO.FileMode]::CreateNew)
    $zip = New-Object IO.Compression.ZipArchive($stream, [IO.Compression.ZipArchiveMode]::Create, $false)
    try {
        $entries = @([pscustomobject]@{ name = 'receipt.json'; value = $receipt | ConvertTo-Json -Depth 20 -Compress },
            [pscustomobject]@{ name = 'stdout.txt'; value = $(if ($Fault -eq 'log-quota') { 'o' * 600 } else { 'ok' }) },
            [pscustomobject]@{ name = 'stderr.txt'; value = $(if ($Fault -eq 'log-quota') { 'e' * 600 } else { '' }) })
        foreach ($file in $files) { $entries += [pscustomobject]@{ name = $(if ($Fault -eq 'case') { 'FILES/' + $file.path } else { 'files/' + $file.path }); value = $file.content } }
        if ($Fault -eq 'extra') { $entries += [pscustomobject]@{ name = 'extra.txt'; value = 'unrequested' } }
        foreach ($item in $entries) {
            $entry = $zip.CreateEntry($item.name, [IO.Compression.CompressionLevel]::NoCompression)
            $output = $entry.Open()
            try { $bytes = [Text.Encoding]::UTF8.GetBytes([string]$item.value); $output.Write($bytes, 0, $bytes.Length) } finally { $output.Dispose() }
        }
    } finally { $zip.Dispose(); $stream.Dispose() }
    return [pscustomobject]@{ Directory = $directory; Archive = $archive; Destination = Join-Path $directory 'published'; Journal = $journal; Packet = [pscustomobject]@{ receipt = $receipt; archiveBytes = (Get-Item -LiteralPath $archive).Length } }
}

Add-EzVmTest 'workstation artifact publication verifies actual file digest and retains exact receipt' {
    $fixture = New-EzVmWorkstationArtifactFixture
    try {
        & (Get-Module EzVm) { param($f) Expand-EzVmWorkstationArchive -ArchivePath $f.Archive -Destination $f.Destination -Packet $f.Packet -Journal $f.Journal } $fixture
        Assert-EzVmEqual ([IO.File]::ReadAllText((Join-Path $fixture.Destination 'files/result.txt'))) 'artifact'
        $receipt = Read-EzVmJson -Path (Join-Path $fixture.Destination 'receipt.json') -SchemaVersion 1
        Assert-EzVmEqual $receipt.runId $fixture.Journal.runId
        $null = Assert-EzVmThrows { & (Get-Module EzVm) { param($f) Expand-EzVmWorkstationArchive -ArchivePath $f.Archive -Destination $f.Destination -Packet $f.Packet -Journal $f.Journal } $fixture } 'destination appeared'
        Assert-EzVmEqual ([IO.File]::ReadAllText((Join-Path $fixture.Destination 'files/result.txt'))) 'artifact'
    } finally { Remove-EzVmTestDirectory $fixture.Directory }
}

foreach ($fault in @('case', 'digest', 'log-quota', 'artifact-quota', 'extra')) {
    Add-EzVmTest -Name ('workstation artifact boundary refuses ' + $fault) -Data $fault -ScriptBlock {
        param($fault)
        $fixture = New-EzVmWorkstationArtifactFixture -Fault $fault
        try {
            $null = Assert-EzVmThrows { & (Get-Module EzVm) { param($f) Expand-EzVmWorkstationArchive -ArchivePath $f.Archive -Destination $f.Destination -Packet $f.Packet -Journal $f.Journal } $fixture } 'archive|digest|byte limit'
            Assert-EzVmTrue (-not (Test-Path -LiteralPath $fixture.Destination))
        } finally { Remove-EzVmTestDirectory $fixture.Directory }
    }
}

Add-EzVmTest 'workstation stale reset generation leaves actual QCOW2 fixture bytes and operation journal unchanged' {
    $fixture = New-EzVmSnapshotFixture
    try {
        $before = Get-EzVmFileDigest -Path $fixture.Disk -Algorithm SHA256
        $paths = Get-EzVmInstanceRuntimePaths -Root $fixture.Root -InstanceName $fixture.Intent.name
        $wrong = if ($fixture.Intent.identityGeneration -cne ('a' * 32)) { 'a' * 32 } else { 'b' * 32 }
        $null = Assert-EzVmThrows {
            Reset-EzVmManagedInstance -Root $fixture.Root -InstanceName $fixture.Intent.name -ExpectedIdentityGeneration $wrong -QemuImgRunner $fixture.Runner -ProcessProvider { @() }
        } 'identity generation changed'
        Assert-EzVmEqual $fixture.State.Calls.Count 0
        Assert-EzVmEqual (Get-EzVmFileDigest -Path $fixture.Disk -Algorithm SHA256) $before
        Assert-EzVmTrue (-not (Test-Path -LiteralPath $paths.Operation))
        Assert-EzVmEqual (Get-EzVmInstanceIntent -Root $fixture.Root -InstanceName $fixture.Intent.name).identityGeneration $fixture.Intent.identityGeneration
    } finally { Remove-EzVmSnapshotFixture $fixture }
}

Add-EzVmTest 'workstation matching reset generation rotates identity and rejects subsequent old generation' {
    $fixture = New-EzVmSnapshotFixture
    try {
        $old = $fixture.Intent.identityGeneration
        $result = Reset-EzVmManagedInstance -Root $fixture.Root -InstanceName $fixture.Intent.name -ExpectedIdentityGeneration $old -QemuImgRunner $fixture.Runner -ProcessProvider { @() }
        Assert-EzVmTrue ($result.identityGeneration -cne $old)
        Assert-EzVmTrue ($fixture.State.Calls.Count -gt 0)
        $fixture.State.Calls.Clear()
        $null = Assert-EzVmThrows {
            Reset-EzVmManagedInstance -Root $fixture.Root -InstanceName $fixture.Intent.name -ExpectedIdentityGeneration $old -QemuImgRunner $fixture.Runner -ProcessProvider { @() }
        } 'identity generation changed'
        Assert-EzVmEqual $fixture.State.Calls.Count 0
    } finally { Remove-EzVmSnapshotFixture $fixture }
}

Add-EzVmTest 'workstation missing promisor blob cannot execute configured remote helper' {
    $fixture = New-EzVmWorkstationFixture
    $oldPath = $env:PATH; $oldSentinel = $env:EZVM_WORKSTATION_TEST_SENTINEL
    try {
        $helpers = Join-Path $fixture.Directory 'local protocol helper'
        [void][IO.Directory]::CreateDirectory($helpers)
        $sentinel = Join-Path $fixture.Directory 'helper invoked.txt'
        $helper = Join-Path $helpers 'git-remote-ezvmsentinel'
        $scriptText = '#!/bin/sh' + [char]10 + 'printf invoked > "$EZVM_WORKSTATION_TEST_SENTINEL"' + [char]10 + 'exit 1' + [char]10
        [IO.File]::WriteAllText($helper, $scriptText, (New-Object Text.UTF8Encoding($false)))
        if (-not $script:EzVmIsWindowsHost) { $null = & chmod 700 -- $helper }
        $env:PATH = $helpers + [IO.Path]::PathSeparator + $oldPath
        $env:EZVM_WORKSTATION_TEST_SENTINEL = $sentinel
        $git = Get-Command git -CommandType Application | Select-Object -First 1
        $null = Assert-EzVmThrows {
            & (Get-Module EzVm) { param($g, $r) Invoke-EzVmWorkstationProcess -FilePath $g -ArgumentList @('-C', $r, '-c', 'protocol.ezvmsentinel.allow=always', 'ls-remote', 'ezvmsentinel::fixture') -MaximumBytes 8192 -TimeoutSeconds 15 } $git.Source $fixture.Repository
        }
        Assert-EzVmTrue (Test-Path -LiteralPath $sentinel) 'Positive control must prove the local helper is callable.'
        Remove-Item -LiteralPath $sentinel -Force
        $blob = (& git -C $fixture.Repository rev-parse ($fixture.Commit + ':main.txt')).Trim()
        $object = Join-Path (Join-Path $fixture.Repository '.git/objects') ($blob.Substring(0, 2) + '/' + $blob.Substring(2))
        Remove-Item -LiteralPath $object -Force
        $null = & git -C $fixture.Repository config remote.origin.url ezvmsentinel::fixture
        $null = & git -C $fixture.Repository config remote.origin.promisor true
        $null = & git -C $fixture.Repository config extensions.partialClone origin
        $null = Assert-EzVmThrows {
            & (Get-Module EzVm) { param($r, $b) Invoke-EzVmWorkstationGit -Repository $r -Arguments @('cat-file', '-s', $b) } $fixture.Repository $blob
        } 'transport failed'
        Assert-EzVmTrue (-not (Test-Path -LiteralPath $sentinel)) 'Missing-object inspection must not execute the configured helper.'
    } finally {
        $env:PATH = $oldPath; $env:EZVM_WORKSTATION_TEST_SENTINEL = $oldSentinel
        Remove-EzVmTestDirectory $fixture.Directory
    }
}
