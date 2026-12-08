function New-EzVmWorkstationFixture {
    $directory = New-EzVmTestDirectory 'workstation source'
    $repository = Join-Path $directory 'source repository'
    [void][IO.Directory]::CreateDirectory($repository)
    $null = & git init -q -- $repository
    if ($LASTEXITCODE -ne 0) { throw 'Git fixture initialization failed.' }
    [IO.File]::WriteAllText((Join-Path $repository 'main.txt'), ('pinned source' + [char]10), (New-Object Text.UTF8Encoding($false)))
    $null = & git -C $repository add -- main.txt
    $null = & git -C $repository -c user.name=EZVM-Test -c user.email=test@example.invalid commit -q -m fixture
    if ($LASTEXITCODE -ne 0) { throw 'Git fixture commit failed.' }
    $commit = (& git -C $repository rev-parse HEAD).Trim()
    $spec = Get-Content -LiteralPath (Join-Path $script:EzVmRepositoryRoot 'examples/workstation-task.json') -Raw | ConvertFrom-Json
    $spec.repository = $repository; $spec.revision = $commit; $spec.outputDirectory = Join-Path $directory 'output'
    $spec.instanceName = 'agent.one'; $spec.argv = @('cat', 'main.txt'); $spec.artifacts = @('result.txt')
    $path = Join-Path $directory 'task.json'
    [IO.File]::WriteAllText($path, ($spec | ConvertTo-Json -Depth 20), (New-Object Text.UTF8Encoding($false)))
    return [pscustomobject]@{ Directory = $directory; Repository = $repository; Commit = $commit; Spec = $spec; SpecPath = $path }
}

function New-EzVmWorkstationTestArchive {
    param($Fixture)
    $archive = Join-Path $Fixture.Directory ([Guid]::NewGuid().ToString('N') + '.zip')
    & (Get-Module EzVm) {
        param($repository, $commit, $archive)
        $git = Get-Command git -CommandType Application | Select-Object -First 1
        $null = Invoke-EzVmWorkstationProcess -FilePath $git.Source -ArgumentList (Get-EzVmWorkstationGitArguments $repository @('archive', '--format=zip', '-0', $commit)) -Destination $archive -MaximumBytes 1048576 -ClearGitEnvironment -Environment (Get-EzVmWorkstationGitEnvironment)
    } $Fixture.Repository $Fixture.Commit $archive
    return $archive
}

Add-EzVmTest 'workstation plan uses pinned committed files and does not create runtime' {
    $fixture = New-EzVmWorkstationFixture
    $bundle = New-EzVmCheckoutFixture 'workstation plan bundle'
    try {
        [IO.File]::WriteAllText((Join-Path $fixture.Repository 'main.txt'), 'dirty contents ignored')
        [IO.File]::WriteAllText((Join-Path $fixture.Repository 'untracked.txt'), 'not staged')
        $plan = Get-EzVmWorkstationPlan -Root $bundle -SpecPath $fixture.SpecPath
        Assert-EzVmEqual $plan.sourceCommit $fixture.Commit
        Assert-EzVmEqual $plan.sourceFileCount 1
        Assert-EzVmEqual $plan.sourceBytes 14
        Assert-EzVmTrue (-not (Test-Path -LiteralPath (Join-Path $bundle 'runtime')))
        $archive = New-EzVmWorkstationTestArchive $fixture
        $valid = & (Get-Module EzVm) { param($f, $a) Test-EzVmWorkstationInputArchive -ArchivePath $a -Repository $f.Repository -Commit $f.Commit -MaximumBytes 65536 } $fixture $archive
        Assert-EzVmTrue $valid
    } finally { Remove-EzVmTestDirectory $fixture.Directory; Remove-EzVmTestDirectory $bundle }
}

Add-EzVmTest 'workstation ignores replacement refs and disables lazy network source access' {
    $fixture = New-EzVmWorkstationFixture
    try {
        [IO.File]::WriteAllText((Join-Path $fixture.Repository 'other.txt'), 'other')
        $null = & git -C $fixture.Repository add -- other.txt
        $null = & git -C $fixture.Repository -c user.name=EZVM-Test -c user.email=test@example.invalid commit -q -m replacement
        $replacement = (& git -C $fixture.Repository rev-parse HEAD).Trim()
        $null = & git -C $fixture.Repository replace $fixture.Commit $replacement
        $entries = @(& (Get-Module EzVm) { param($f) Get-EzVmWorkstationSourceEntries -Repository $f.Repository -Commit $f.Commit -MaximumBytes 65536 } $fixture)
        Assert-EzVmEqual $entries.Count 1
        Assert-EzVmEqual $entries[0].path 'main.txt'
        $arguments = & (Get-Module EzVm) { Get-EzVmWorkstationGitArguments '.' @('cat-file', '-t', 'HEAD') }
        Assert-EzVmTrue ($arguments -contains '--no-lazy-fetch')
        Assert-EzVmTrue ($arguments -contains '--no-replace-objects')
        Assert-EzVmTrue ($arguments -contains 'protocol.allow=never')
    } finally { Remove-EzVmTestDirectory $fixture.Directory }
}

foreach ($attribute in @('export-ignore', 'export-subst')) {
    Add-EzVmTest -Name ('workstation refuses local Git attribute transformation ' + $attribute) -Data $attribute -ScriptBlock {
        param($attribute)
        $fixture = New-EzVmWorkstationFixture
        try {
            if ($attribute -eq 'export-subst') {
                [IO.File]::WriteAllText((Join-Path $fixture.Repository 'main.txt'), '$Format:%H$')
                $null = & git -C $fixture.Repository add -- main.txt
                $null = & git -C $fixture.Repository -c user.name=EZVM-Test -c user.email=test@example.invalid commit -q -m substitution
                $fixture.Commit = (& git -C $fixture.Repository rev-parse HEAD).Trim()
            }
            [IO.File]::WriteAllText((Join-Path $fixture.Repository '.git/info/attributes'), ('main.txt ' + $attribute))
            $archive = New-EzVmWorkstationTestArchive $fixture
            $null = Assert-EzVmThrows { & (Get-Module EzVm) { param($f, $a) Test-EzVmWorkstationInputArchive -ArchivePath $a -Repository $f.Repository -Commit $f.Commit -MaximumBytes 65536 } $fixture $archive } 'pinned Git|export-ignore'
        } finally { Remove-EzVmTestDirectory $fixture.Directory }
    }
}

Add-EzVmTest 'workstation rejects boolean limits unknown fields and implicit networking' {
    $fixture = New-EzVmWorkstationFixture
    try {
        foreach ($mutation in @({ param($s) $s.limits.processes = $true }, { param($s) $s.networkPolicy = 'auto' }, { param($s) $s | Add-Member NoteProperty unexpected 'ignored' })) {
            $candidate = $fixture.Spec | ConvertTo-Json -Depth 20 | ConvertFrom-Json
            & $mutation $candidate
            $null = Assert-EzVmThrows { & (Get-Module EzVm) { param($s) Assert-EzVmWorkstationSpec $s } $candidate }
        }
    } finally { Remove-EzVmTestDirectory $fixture.Directory }
}

foreach ($stream in @('Out', 'Error')) {
    Add-EzVmTest -Name ('workstation host transport bounds actual ' + $stream + ' bytes') -Data $stream -ScriptBlock {
        param($stream)
        $executable = Join-Path $PSHOME $(if ($script:EzVmIsWindowsHost) { if ($PSVersionTable.PSVersion.Major -eq 5) { 'powershell.exe' } else { 'pwsh.exe' } } else { 'pwsh' })
        $command = '[Console]::' + $stream + '.Write((''x'' * 20000))'
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        $null = Assert-EzVmThrows { & (Get-Module EzVm) { param($e, $c) Invoke-EzVmWorkstationProcess -FilePath $e -ArgumentList @('-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand', $c) -MaximumBytes 1024 -TimeoutSeconds 15 } $executable $encoded } 'byte cap'
    }
}

Add-EzVmTest 'workstation bounded host transport preserves binary length and deadline' {
    $directory = New-EzVmTestDirectory 'workstation transport'
    try {
        $executable = Join-Path $PSHOME $(if ($script:EzVmIsWindowsHost) { if ($PSVersionTable.PSVersion.Major -eq 5) { 'powershell.exe' } else { 'pwsh.exe' } } else { 'pwsh' })
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('[Console]::OpenStandardOutput().Write([byte[]]@(0, 255, 10), 0, 3)'))
        $destination = Join-Path $directory 'binary file.bin'
        $result = & (Get-Module EzVm) { param($e, $c, $d) Invoke-EzVmWorkstationProcess -FilePath $e -ArgumentList @('-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand', $c) -Destination $d -MaximumBytes 3 } $executable $encoded $destination
        Assert-EzVmEqual $result.bytes 3
        Assert-EzVmEqual ([IO.File]::ReadAllBytes($destination)) ([byte[]]@(0, 255, 10))
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Start-Sleep -Seconds 30'))
        $null = Assert-EzVmThrows { & (Get-Module EzVm) { param($e, $c) Invoke-EzVmWorkstationProcess -FilePath $e -ArgumentList @('-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand', $c) -MaximumBytes 1024 -TimeoutSeconds 1 } $executable $encoded } 'deadline'
    } finally { Remove-EzVmTestDirectory $directory }
}

Add-EzVmTest 'workstation receipt refuses false success boolean exit and wrong network policy' {
    $journal = [pscustomobject]@{ runId = 'a'; instanceName = 'agent.one'; inputSha256 = 'b'; cloudInstanceId = 'c'; jobSha256 = 'd'; plan = [pscustomobject]@{ sourceCommit = 'e'; spec = [pscustomobject]@{ networkPolicy = 'offline' } } }
    $receipt = [pscustomobject]@{ runId = 'a'; instanceName = 'agent.one'; inputSha256 = 'b'; cloudInstanceId = 'c'; jobSha256 = 'd'; sourceCommit = 'e'; networkPolicy = 'offline'; cleanupVerified = $true; outcome = 'succeeded'; exitCode = 0; outputLimitExceeded = $false; artifactFiles = @(); artifactErrors = @() }
    & (Get-Module EzVm) { param($r, $j) Assert-EzVmWorkstationReceipt $r $j } $receipt $journal
    foreach ($mutation in @({ param($r) $r.exitCode = 1 }, { param($r) $r.exitCode = $false }, { param($r) $r.outputLimitExceeded = $true }, { param($r) $r.networkPolicy = 'nat' })) {
        $candidate = $receipt | ConvertTo-Json -Depth 10 | ConvertFrom-Json
        & $mutation $candidate
        $null = Assert-EzVmThrows { & (Get-Module EzVm) { param($r, $j) Assert-EzVmWorkstationReceipt $r $j } $candidate $journal }
    }
}

Add-EzVmTest 'workstation reset generation must be explicit valid when supplied' {
    foreach ($generation in @('', 'not-a-generation', $null)) {
        $null = Assert-EzVmThrows { Reset-EzVmManagedInstance -InstanceName test -ExpectedIdentityGeneration $generation } 'ExpectedIdentityGeneration'
    }
}
