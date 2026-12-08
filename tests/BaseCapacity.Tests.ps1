Add-EzVmTest -Name 'Base capacity: reservation counts recipe resources and serializes admission until prelaunch release' -ScriptBlock {
    $root = New-EzVmCheckoutFixture -Prefix 'base capacity reservation'
    $lease = $null
    try {
        $module = Get-Module EzVm
        $lease = & $module { param($r) Enter-EzVmBaseCapacityReservation -Root $r -BuildId ('a' * 32) -Cpus 2 -MemoryMiB 4096 -ProcessProvider { @() } } $root
        $report = Get-EzVmCapacityReport -Root $root -ProcessProvider { @() }
        Assert-EzVmEqual $report.assigned.guests 1
        Assert-EzVmEqual $report.assigned.cpus 2
        Assert-EzVmEqual $report.assigned.memoryMiB 4096
        Assert-EzVmEqual $report.status 'unknown'
        Assert-EzVmEqual $report.preparedBase.state 'RESERVED'
        Assert-EzVmThrows { & $module { param($r) Enter-EzVmCapacityLock -Root $r -TimeoutMilliseconds 50 } $root } 'capacity admission' | Out-Null
        $intent = New-EzVmSshTestIntent
        Assert-EzVmThrows { & $module { param($r, $i) Assert-EzVmStartCapacity -Root $r -Intent $i -ProcessProvider { @() } } $root $intent } 'ownership is ambiguous' | Out-Null
        & $module { param($value) Exit-EzVmBaseCapacityReservation -Reservation $value } $lease
        Assert-EzVmTrue (-not [IO.File]::Exists($lease.Path))
        Assert-EzVmEqual (Get-EzVmCapacityReport -Root $root -ProcessProvider { @() }).assigned.guests 0
    }
    finally {
        if ($null -ne $lease) { & (Get-Module EzVm) { param($value) Exit-EzVmBaseCapacityReservation -Reservation $value } $lease }
        Remove-EzVmTestDirectory $root
    }
}

Add-EzVmTest -Name 'Base capacity: unproved child exit retains charged evidence and blocks later builders' -ScriptBlock {
    $root = New-EzVmCheckoutFixture -Prefix 'base capacity uncertain'
    $lease = $null
    try {
        $module = Get-Module EzVm
        $lease = & $module { param($r) Enter-EzVmBaseCapacityReservation -Root $r -BuildId ('a' * 32) -Cpus 2 -MemoryMiB 4096 -ProcessProvider { @() } } $root
        & $module { param($value) Set-EzVmBaseCapacityReservationState -Reservation $value -State LAUNCHING } $lease
        # This control injects uncertain process evidence; it launches no process.
        $lease.LaunchAttempted = $true
        & $module { param($value) Exit-EzVmBaseCapacityReservation -Reservation $value } $lease
        $preimage = [IO.File]::ReadAllText($lease.Path)
        $report = Get-EzVmCapacityReport -Root $root -ProcessProvider { @() }
        Assert-EzVmEqual $report.preparedBase.state 'UNCERTAIN'
        Assert-EzVmEqual $report.assigned.memoryMiB 4096
        Assert-EzVmEqual $report.status 'unknown'
        Assert-EzVmThrows { & $module { param($r) Enter-EzVmBaseCapacityReservation -Root $r -BuildId ('b' * 32) -Cpus 2 -MemoryMiB 4096 -ProcessProvider { @() } } $root } 'ownership is ambiguous' | Out-Null
        Assert-EzVmEqual ([IO.File]::ReadAllText($lease.Path)) $preimage
    }
    finally {
        if ($null -ne $lease) { & (Get-Module EzVm) { param($value) Exit-EzVmBaseCapacityReservation -Reservation $value } $lease }
        Remove-EzVmTestDirectory $root
    }
}

Add-EzVmTest -Name 'Base capacity: exact owning invocation releases only after positive exit evidence' -ScriptBlock {
    $root = New-EzVmCheckoutFixture -Prefix 'base capacity exit'
    $lease = $null
    try {
        $module = Get-Module EzVm
        $lease = & $module { param($r) Enter-EzVmBaseCapacityReservation -Root $r -BuildId ('a' * 32) -Cpus 2 -MemoryMiB 4096 -ProcessProvider { @() } } $root
        & $module { param($value) Set-EzVmBaseCapacityReservationState -Reservation $value -State LAUNCHING } $lease
        $lease.LaunchAttempted = $true
        $lease.ExitProven = $true
        & $module { param($value) Exit-EzVmBaseCapacityReservation -Reservation $value } $lease
        Assert-EzVmTrue (-not [IO.File]::Exists($lease.Path))
        Assert-EzVmEqual (Get-EzVmCapacityReport -Root $root -ProcessProvider { @() }).status 'within-limit'
    }
    finally {
        if ($null -ne $lease) { & (Get-Module EzVm) { param($value) Exit-EzVmBaseCapacityReservation -Reservation $value } $lease }
        Remove-EzVmTestDirectory $root
    }
}

Add-EzVmTest -Name 'Base capacity: changed reservation is never deleted by a former owner' -ScriptBlock {
    $root = New-EzVmCheckoutFixture -Prefix 'base capacity replacement'
    $lease = $null
    try {
        $module = Get-Module EzVm
        $lease = & $module { param($r) Enter-EzVmBaseCapacityReservation -Root $r -BuildId ('a' * 32) -Cpus 2 -MemoryMiB 4096 -ProcessProvider { @() } } $root
        $replacement = Read-EzVmJson -Path $lease.Path -SchemaVersion 1
        $replacement.buildId = 'b' * 32
        Write-EzVmJson -Path $lease.Path -Value $replacement -SchemaVersion 1
        Assert-EzVmThrows { & $module { param($value) Exit-EzVmBaseCapacityReservation -Reservation $value } $lease } 'reservation changed' | Out-Null
        Assert-EzVmTrue ($null -eq $lease.Lock)
        Assert-EzVmEqual (Read-EzVmJson -Path $lease.Path -SchemaVersion 1).buildId ('b' * 32)
    }
    finally {
        if ($null -ne $lease) { & (Get-Module EzVm) { param($value) Exit-EzVmBaseCapacityReservation -Reservation $value } $lease }
        Remove-EzVmTestDirectory $root
    }
}

Add-EzVmTest -Name 'Base capacity: corrupt reservation remains a fail-closed admission blocker' -ScriptBlock {
    $root = New-EzVmCheckoutFixture -Prefix 'base capacity malformed'
    try {
        $paths = Get-EzVmPaths -Root $root
        [void][IO.Directory]::CreateDirectory($paths.Locks)
        $path = Join-Path $paths.Locks 'prepared-base-capacity.json'
        [IO.File]::WriteAllText($path, '{broken')
        Assert-EzVmEqual (Get-EzVmCapacityReport -Root $root -ProcessProvider { @() }).status 'unknown'
        Assert-EzVmThrows { & (Get-Module EzVm) { param($r) Enter-EzVmBaseCapacityReservation -Root $r -BuildId ('a' * 32) -Cpus 2 -MemoryMiB 4096 -ProcessProvider { @() } } $root } 'ownership is ambiguous' | Out-Null
        Assert-EzVmEqual ([IO.File]::ReadAllText($path)) '{broken'
    }
    finally { Remove-EzVmTestDirectory $root }
}

Add-EzVmTest -Name 'Base capacity: actual build path checks guest CPU and memory totals before provisioning' -ScriptBlock {
    $fixture = New-EzVmRuntimeFixture
    try {
        $null = Start-EzVmRuntimeFixtureInstance $fixture
        $observed = [pscustomobject]@{ Calls = 0 }
        $runner = { param($context) $observed.Calls++; throw 'Guest callback must not run after refused admission.' }.GetNewClosure()
        foreach ($limit in @('{"maxRunningGuests":1}', '{"maxTotalCpus":3}', '{"maxTotalMemoryMiB":6143}')) {
            Set-EzVmTestUserConfiguration $fixture.Root ('{"schemaVersion":1,"capacity":' + $limit + '}')
            Assert-EzVmThrows {
                Invoke-EzVmBaseBuild -Root $fixture.Root -Accelerator tcg -BuildTimeoutSeconds 60 -QemuStatusProvider $fixture.BaseFixture.QemuStatusProvider -SourceProvider $fixture.BaseFixture.SourceProvider -QemuImgRunner $fixture.BaseFixture.QemuImgRunner -GuestRunner $runner -ProcessProvider $fixture.ProcessProvider
            } 'Prepared-base capacity would be exceeded' | Out-Null
        }
        Assert-EzVmEqual $observed.Calls 0
        Assert-EzVmEqual $fixture.State.LaunchCount 1
    }
    finally { Remove-EzVmRuntimeFixture $fixture }
}

Add-EzVmTest -Name 'Base capacity: real owned provisioning child cleanup proves exit before capacity release' -ScriptBlock {
    $root = New-EzVmCheckoutFixture -Prefix 'base capacity owned child'
    $lease = $seed = $null
    try {
        $module = Get-Module EzVm
        $lease = & $module { param($r) Enter-EzVmBaseCapacityReservation -Root $r -BuildId ('a' * 32) -Cpus 2 -MemoryMiB 4096 -ProcessProvider { @() } } $root
        $serial = Join-Path $root 'controlled-serial.log'
        $encodedFailure = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('controlled provisioning child failure'))
        $code = '[IO.File]::WriteAllText(''' + $serial.Replace("'", "''") + ''', ''EZVM_BASE_FAILURE_B64=' + $encodedFailure + ''' + [char]10); Start-Sleep -Seconds 30'
        $executable = if ($script:EzVmIsWindowsHost) {
            Join-Path $PSHOME $(if ($PSVersionTable.PSVersion.Major -eq 5) { 'powershell.exe' } else { 'pwsh.exe' })
        } else { Join-Path $PSHOME 'pwsh' }
        $arguments = @('-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand', [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code)))
        $seed = Start-EzVmSeedServer -UserData 'fixture' -MetaData 'fixture' -TimeoutSeconds 30
        Assert-EzVmThrows {
            & $module {
                param($exe, $arguments, $r, $seed, $serial, $reservation)
                Invoke-EzVmBaseProvisioningVm -QemuSystem $exe -ArgumentList $arguments -WorkingDirectory $r -SeedServer $seed -SerialLog $serial -BuildId ('a' * 32) -TimeoutSeconds 30 -CapacityReservation $reservation
            } $executable $arguments $root $seed $serial $lease
        } 'controlled provisioning child failure' | Out-Null
        Assert-EzVmTrue $lease.LaunchAttempted
        Assert-EzVmTrue $lease.ExitProven
        Assert-EzVmTrue ($lease.Record.processPid -gt 0)
        Assert-EzVmTrue ($lease.Record.processStartTimeUtc.Length -gt 0)
        & $module { param($value) Exit-EzVmBaseCapacityReservation -Reservation $value } $lease
        Assert-EzVmTrue (-not [IO.File]::Exists($lease.Path))
    }
    finally {
        if ($null -ne $seed) { Stop-EzVmSeedServer -Server $seed }
        if ($null -ne $lease) { & (Get-Module EzVm) { param($value) Exit-EzVmBaseCapacityReservation -Reservation $value } $lease }
        Remove-EzVmTestDirectory $root
    }
}
