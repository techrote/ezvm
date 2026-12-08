function New-EzVmCapacityPeer {
    param([object]$Fixture, [string]$Name = 'capacity-peer', [int]$Cpus = 2, [int]$MemoryMiB = 2048)
    return New-EzVmManagedInstance -Root $Fixture.Root -InstanceName $Name -BaseId $Fixture.BaseId -Cpus $Cpus -MemoryMiB $MemoryMiB -QemuImgRunner $Fixture.StorageRunner -PortProbe { $true }
}

function Start-EzVmCapacityPeer {
    param([object]$Fixture, [string]$Name = 'capacity-peer')
    return Start-EzVmInstance -Root $Fixture.Root -InstanceName $Name -Accelerator tcg -StartupTimeoutSeconds 3 -QemuImgRunner $Fixture.StorageRunner -QemuStatusProvider $Fixture.QemuStatusProvider -ProcessProvider $Fixture.ProcessProvider -ProcessLauncher $Fixture.ProcessLauncher -QmpInvoker $Fixture.QmpInvoker
}

Add-EzVmTest -Name 'Capacity: empty-root diagnosis is read-only and publishes explicit root-scoped ceilings' -ScriptBlock {
    $root = New-EzVmCheckoutFixture -Prefix 'capacity empty root'
    try {
        $report = Get-EzVmCapacityReport -Root $root -ProcessProvider { @() }
        Assert-EzVmEqual $report.schemaVersion 1
        Assert-EzVmEqual $report.status 'within-limit'
        Assert-EzVmEqual $report.limits.guests 4
        Assert-EzVmEqual $report.limits.cpus 16
        Assert-EzVmEqual $report.limits.memoryMiB 32768
        Assert-EzVmEqual $report.assigned.guests 0
        Assert-EzVmTrue ($report.scope -match 'this ezvm root')
        Assert-EzVmTrue (-not (Test-Path -LiteralPath (Join-Path $root 'runtime')))
    }
    finally { Remove-EzVmTestDirectory $root }
}

Add-EzVmTest -Name 'Capacity: configuration overrides are strict and retain unrelated defaults' -ScriptBlock {
    $root = New-EzVmCheckoutFixture -Prefix 'capacity configuration'
    try {
        Set-EzVmTestUserConfiguration $root '{"schemaVersion":1,"capacity":{"maxRunningGuests":2}}'
        $configuration = Get-EzVmConfiguration -Root $root
        Assert-EzVmEqual $configuration.capacity.maxRunningGuests 2
        Assert-EzVmEqual $configuration.capacity.maxTotalCpus 16
        foreach ($bad in @(
            '{"maxRunningGuests":0}', '{"maxRunningGuests":65}', '{"maxTotalCpus":0}',
            '{"maxTotalMemoryMiB":511}', '{"maxRunningGuests":true}', '{"maxTotalCpus":"4"}',
            '{"maxTotalMemoryMiB":1048577}', '{"unlimited":true}'
        )) {
            Set-EzVmTestUserConfiguration $root ('{"schemaVersion":1,"capacity":' + $bad + '}')
            Assert-EzVmThrows { Get-EzVmConfiguration -Root $root } | Out-Null
        }
    }
    finally { Remove-EzVmTestDirectory $root }
}

Add-EzVmTest -Name 'Capacity: exact aggregate boundaries admit two real control-plane launches then refuse a third' -ScriptBlock {
    $fixture = New-EzVmRuntimeFixture
    try {
        $null = New-EzVmCapacityPeer $fixture 'capacity-peer' 3 4096
        $null = New-EzVmCapacityPeer $fixture 'capacity-third' 1 512
        Set-EzVmTestUserConfiguration $fixture.Root '{"schemaVersion":1,"capacity":{"maxRunningGuests":2,"maxTotalCpus":5,"maxTotalMemoryMiB":6144}}'
        $null = Start-EzVmRuntimeFixtureInstance $fixture
        $null = Start-EzVmCapacityPeer $fixture
        $report = Get-EzVmCapacityReport -Root $fixture.Root -ProcessProvider $fixture.ProcessProvider
        Assert-EzVmEqual $report.assigned.guests 2
        Assert-EzVmEqual $report.assigned.cpus 5
        Assert-EzVmEqual $report.assigned.memoryMiB 6144
        Assert-EzVmEqual $report.remaining.guests 0
        Assert-EzVmEqual $report.remaining.cpus 0
        Assert-EzVmEqual $report.remaining.memoryMiB 0
        Assert-EzVmThrows { Start-EzVmCapacityPeer $fixture 'capacity-third' } -MessagePattern 'capacity would be exceeded' | Out-Null
        Assert-EzVmEqual $fixture.State.LaunchCount 2
        Assert-EzVmEqual (Get-EzVmInstanceStatus -Root $fixture.Root -InstanceName 'capacity-third' -ProcessProvider $fixture.ProcessProvider).state 'CREATED'
    }
    finally { Remove-EzVmRuntimeFixture $fixture }
}

Add-EzVmTest -Name 'Capacity: guest count CPU and memory each independently block admission before launch' -ScriptBlock {
    $fixture = New-EzVmRuntimeFixture
    try {
        $null = New-EzVmCapacityPeer $fixture
        $null = Start-EzVmRuntimeFixtureInstance $fixture
        foreach ($limit in @('{"maxRunningGuests":1}', '{"maxTotalCpus":3}', '{"maxTotalMemoryMiB":4095}')) {
            Set-EzVmTestUserConfiguration $fixture.Root ('{"schemaVersion":1,"capacity":' + $limit + '}')
            Assert-EzVmThrows { Start-EzVmCapacityPeer $fixture } -MessagePattern 'capacity would be exceeded' | Out-Null
            Assert-EzVmEqual $fixture.State.LaunchCount 1
        }
    }
    finally { Remove-EzVmRuntimeFixture $fixture }
}

Add-EzVmTest -Name 'Capacity: STARTING and STOPPING processes retain their assigned reservations' -ScriptBlock {
    $fixture = New-EzVmRuntimeFixture
    try {
        $null = Start-EzVmRuntimeFixtureInstance $fixture
        $runtime = Get-EzVmRuntimeFixtureState $fixture
        $runtimePath = (Get-EzVmInstanceRuntimePaths -Root $fixture.Root -InstanceName $fixture.InstanceName).Runtime
        foreach ($state in @('STARTING', 'STOPPING')) {
            $runtime.state = $state
            Write-EzVmJson -Path $runtimePath -Value $runtime -SchemaVersion 1
            $report = Get-EzVmCapacityReport -Root $fixture.Root -ProcessProvider $fixture.ProcessProvider
            Assert-EzVmEqual $report.assigned.guests 1
            Assert-EzVmEqual $report.assigned.cpus 2
            Assert-EzVmEqual $report.assigned.memoryMiB 2048
            Assert-EzVmEqual $report.instances[0].state $state
        }
    }
    finally { Remove-EzVmRuntimeFixture $fixture }
}

Add-EzVmTest -Name 'Capacity: corrupt and stale peer ownership fail closed instead of freeing reservations' -ScriptBlock {
    $fixture = New-EzVmRuntimeFixture
    try {
        $null = New-EzVmCapacityPeer $fixture
        $null = Start-EzVmRuntimeFixtureInstance $fixture
        $fixture.State.Processes.Clear()
        $report = Get-EzVmCapacityReport -Root $fixture.Root -ProcessProvider $fixture.ProcessProvider
        Assert-EzVmEqual $report.status 'unknown'
        Assert-EzVmTrue ($report.ambiguousInstances -contains ($fixture.InstanceName + ':STALE'))
        Assert-EzVmThrows { Start-EzVmCapacityPeer $fixture } -MessagePattern 'ownership is ambiguous' | Out-Null
        Assert-EzVmEqual $fixture.State.LaunchCount 1
        $runtimePath = (Get-EzVmInstanceRuntimePaths -Root $fixture.Root -InstanceName $fixture.InstanceName).Runtime
        [IO.File]::WriteAllText($runtimePath, '{broken')
        Assert-EzVmThrows { Start-EzVmCapacityPeer $fixture } -MessagePattern 'ownership is ambiguous' | Out-Null
        Assert-EzVmEqual $fixture.State.LaunchCount 1
    }
    finally { Remove-EzVmRuntimeFixture $fixture }
}

Add-EzVmTest -Name 'Capacity: lowering a ceiling never prevents graceful stop or destroys guest data' -ScriptBlock {
    $fixture = New-EzVmRuntimeFixture
    try {
        $null = Start-EzVmRuntimeFixtureInstance $fixture
        $diskBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($fixture.Overlay))
        Set-EzVmTestUserConfiguration $fixture.Root '{"schemaVersion":1,"capacity":{"maxTotalMemoryMiB":512}}'
        Assert-EzVmEqual (Get-EzVmCapacityReport -Root $fixture.Root -ProcessProvider $fixture.ProcessProvider).status 'over-limit'
        $stopped = Stop-EzVmInstance -Root $fixture.Root -InstanceName $fixture.InstanceName -ShutdownTimeoutSeconds 3 -ProcessProvider $fixture.ProcessProvider -QmpInvoker $fixture.QmpInvoker
        Assert-EzVmEqual $stopped.state 'STOPPED'
        Assert-EzVmEqual (Get-EzVmCapacityReport -Root $fixture.Root -ProcessProvider $fixture.ProcessProvider).assigned.guests 0
        Assert-EzVmEqual ([Convert]::ToBase64String([IO.File]::ReadAllBytes($fixture.Overlay))) $diskBefore
    }
    finally { Remove-EzVmRuntimeFixture $fixture }
}

Add-EzVmTest -Name 'Capacity: competing admission lock is bounded and stale file is reusable' -ScriptBlock {
    $root = New-EzVmCheckoutFixture -Prefix 'capacity contention'
    $first = $second = $null
    try {
        $module = Get-Module EzVm
        $first = & $module { param($r) Enter-EzVmCapacityLock -Root $r } $root
        $clock = [Diagnostics.Stopwatch]::StartNew()
        Assert-EzVmThrows { & $module { param($r) Enter-EzVmCapacityLock -Root $r -TimeoutMilliseconds 75 } $root } -MessagePattern 'capacity admission' | Out-Null
        Assert-EzVmTrue ($clock.ElapsedMilliseconds -lt 2500)
        $first.Dispose(); $first = $null
        $second = & $module { param($r) Enter-EzVmCapacityLock -Root $r -TimeoutMilliseconds 75 } $root
        Assert-EzVmTrue ($null -ne $second)
    }
    finally {
        if ($null -ne $first) { $first.Dispose() }
        if ($null -ne $second) { $second.Dispose() }
        Remove-EzVmTestDirectory $root
    }
}

Add-EzVmTest -Name 'Capacity: a failed admission releases its lock for a corrected subsequent request' -ScriptBlock {
    $fixture = New-EzVmRuntimeFixture
    try {
        Set-EzVmTestUserConfiguration $fixture.Root '{"schemaVersion":1,"capacity":{"maxTotalMemoryMiB":512}}'
        Assert-EzVmThrows { Start-EzVmRuntimeFixtureInstance $fixture } -MessagePattern 'capacity would be exceeded' | Out-Null
        Assert-EzVmEqual $fixture.State.LaunchCount 0
        Set-EzVmTestUserConfiguration $fixture.Root '{"schemaVersion":1,"capacity":{"maxTotalMemoryMiB":2048}}'
        Assert-EzVmEqual (Start-EzVmRuntimeFixtureInstance $fixture).state 'RUNNING'
        Assert-EzVmEqual $fixture.State.LaunchCount 1
    }
    finally { Remove-EzVmRuntimeFixture $fixture }
}

Add-EzVmTest -Name 'Capacity: task stop generation is checked under lifecycle ownership before QMP or stopped success' -ScriptBlock {
    $fixture = New-EzVmRuntimeFixture
    try {
        $intent = Get-EzVmInstanceIntent -Root $fixture.Root -InstanceName $fixture.InstanceName
        $wrongGeneration = '0' * 32
        if ($wrongGeneration -ceq $intent.identityGeneration) { $wrongGeneration = '1' * 32 }
        Assert-EzVmThrows { Stop-EzVmInstance -Root $fixture.Root -InstanceName $fixture.InstanceName -ExpectedIdentityGeneration $wrongGeneration -ProcessProvider $fixture.ProcessProvider -QmpInvoker $fixture.QmpInvoker } -MessagePattern 'generation changed' | Out-Null
        Assert-EzVmEqual $fixture.State.QmpCalls.Count 0
        foreach ($invalidGeneration in @('', $null, 'not-a-generation')) {
            Assert-EzVmThrows { Stop-EzVmInstance -Root $fixture.Root -InstanceName $fixture.InstanceName -ExpectedIdentityGeneration $invalidGeneration -ProcessProvider $fixture.ProcessProvider -QmpInvoker $fixture.QmpInvoker } -MessagePattern 'ExpectedIdentityGeneration must' | Out-Null
        }
        Assert-EzVmEqual $fixture.State.QmpCalls.Count 0
        $null = Start-EzVmRuntimeFixtureInstance $fixture
        $before = $fixture.State.QmpCalls.Count
        Assert-EzVmThrows { Stop-EzVmInstance -Root $fixture.Root -InstanceName $fixture.InstanceName -ExpectedIdentityGeneration $wrongGeneration -ProcessProvider $fixture.ProcessProvider -QmpInvoker $fixture.QmpInvoker } -MessagePattern 'generation changed' | Out-Null
        Assert-EzVmEqual $fixture.State.QmpCalls.Count $before
        Assert-EzVmEqual (Get-EzVmInstanceStatus -Root $fixture.Root -InstanceName $fixture.InstanceName -ProcessProvider $fixture.ProcessProvider).state 'RUNNING'
        $stopped = Stop-EzVmInstance -Root $fixture.Root -InstanceName $fixture.InstanceName -ExpectedIdentityGeneration $intent.identityGeneration -ShutdownTimeoutSeconds 3 -ProcessProvider $fixture.ProcessProvider -QmpInvoker $fixture.QmpInvoker
        Assert-EzVmEqual $stopped.state 'STOPPED'
    }
    finally { Remove-EzVmRuntimeFixture $fixture }
}
