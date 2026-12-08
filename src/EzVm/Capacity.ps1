# Admission accounts for assigned resources in this ezvm root. It does not claim
# to measure QEMU overhead, unrelated host processes or other portable roots.
function Get-EzVmCapacityReport {
    [CmdletBinding()]
    param(
        [string]$Root = $script:EzVmDefaultRoot,
        [scriptblock]$ProcessProvider
    )

    $configuration = Get-EzVmConfiguration -Root $Root
    $policy = $configuration.capacity
    $instances = New-Object 'System.Collections.Generic.List[object]'
    $ambiguous = New-Object 'System.Collections.Generic.List[string]'
    [long]$guests = 0
    [long]$cpus = 0
    [long]$memoryMiB = 0
    # No independent registry cache or optimistic reservation file is authority.
    # Invalid peers/allocations fail before any new process can be launched.
    foreach ($intent in @(Get-EzVmInstanceRegistry -Root $Root)) {
        $status = Get-EzVmInstanceStatus -Root $Root -InstanceName ([string]$intent.name) -ProcessProvider $ProcessProvider
        $counted = @('STARTING', 'RUNNING', 'STOPPING') -ccontains [string]$status.state
        if ($counted) {
            $guests++
            $cpus += [long]$intent.cpus
            $memoryMiB += [long]$intent.memoryMiB
        }
        elseif (@('CREATED', 'STOPPED') -cnotcontains [string]$status.state) {
            $ambiguous.Add(([string]$intent.name + ':' + [string]$status.state))
        }
        $instances.Add([pscustomobject][ordered]@{
            name = [string]$intent.name
            state = [string]$status.state
            cpus = [int]$intent.cpus
            memoryMiB = [int]$intent.memoryMiB
            counted = [bool]$counted
        })
    }
    $preparedBase = $null
    try {
        $preparedBase = Get-EzVmBaseCapacityReservation -Root $Root
        if ($null -ne $preparedBase) {
            $guests++
            $cpus += [long]$preparedBase.cpus
            $memoryMiB += [long]$preparedBase.memoryMiB
            # Only the owning invocation with its exact process handle can release
            # this record. A surviving record never grants capacity optimistically.
            $ambiguous.Add(('prepared-base:' + $preparedBase.buildId + ':' + $preparedBase.state))
        }
    }
    catch {
        $preparedBase = [pscustomobject]@{ state = 'UNKNOWN'; reason = 'Unreadable prepared-base capacity reservation; preserve it and reconcile ownership.' }
        $ambiguous.Add('prepared-base:UNKNOWN')
    }
    $overLimit = $guests -gt [long]$policy.maxRunningGuests -or
        $cpus -gt [long]$policy.maxTotalCpus -or $memoryMiB -gt [long]$policy.maxTotalMemoryMiB
    return [pscustomobject][ordered]@{
        schemaVersion = 1
        scope = 'assigned resources of managed instances and prepared-base reservations in this ezvm root'
        status = if ($ambiguous.Count -gt 0) { 'unknown' } elseif ($overLimit) { 'over-limit' } else { 'within-limit' }
        limits = [pscustomobject][ordered]@{
            guests = [int]$policy.maxRunningGuests
            cpus = [int]$policy.maxTotalCpus
            memoryMiB = [int]$policy.maxTotalMemoryMiB
        }
        assigned = [pscustomobject][ordered]@{ guests = $guests; cpus = $cpus; memoryMiB = $memoryMiB }
        remaining = [pscustomobject][ordered]@{
            guests = [Math]::Max(0, [long]$policy.maxRunningGuests - $guests)
            cpus = [Math]::Max(0, [long]$policy.maxTotalCpus - $cpus)
            memoryMiB = [Math]::Max(0, [long]$policy.maxTotalMemoryMiB - $memoryMiB)
        }
        ambiguousInstances = [string[]]$ambiguous.ToArray()
        instances = @($instances.ToArray())
        preparedBase = $preparedBase
    }
}

function Assert-EzVmStartCapacity {
    param(
        [string]$Root,
        [Parameter(Mandatory = $true)][object]$Intent,
        [scriptblock]$ProcessProvider
    )

    Assert-EzVmInstanceIntent -Intent $Intent -ExpectedName ([string]$Intent.name)
    $report = Get-EzVmCapacityReport -Root $Root -ProcessProvider $ProcessProvider
    if ($report.status -ceq 'unknown') {
        throw ('Cannot admit another guest while instance ownership is ambiguous: ' + ($report.ambiguousInstances -join ', ') + '. Run status/diagnose and reconcile ownership; no new QEMU process was launched.')
    }
    $candidate = @($report.instances | Where-Object { $_.name -ceq [string]$Intent.name })
    if ($candidate.Count -ne 1 -or @('CREATED', 'STOPPED') -cnotcontains [string]$candidate[0].state) {
        throw 'Capacity admission requires exactly one positively stopped candidate in the current registry. Reconcile instance state before retrying start.'
    }
    if ([int]$candidate[0].cpus -ne [int]$Intent.cpus -or [int]$candidate[0].memoryMiB -ne [int]$Intent.memoryMiB) {
        throw 'The candidate resources changed during capacity admission. Retry using the current durable instance intent.'
    }
    [long]$requestedGuests = $report.assigned.guests + 1
    [long]$requestedCpus = $report.assigned.cpus + [long]$Intent.cpus
    [long]$requestedMemory = $report.assigned.memoryMiB + [long]$Intent.memoryMiB
    if ($requestedGuests -gt $report.limits.guests -or $requestedCpus -gt $report.limits.cpus -or $requestedMemory -gt $report.limits.memoryMiB) {
        throw ("Guest capacity would be exceeded: requested totals guests=$requestedGuests/$($report.limits.guests), vCPU=$requestedCpus/$($report.limits.cpus), memoryMiB=$requestedMemory/$($report.limits.memoryMiB). Stop an unused guest or deliberately adjust runtime/config.json capacity after checking host capacity. No new QEMU process was launched.")
    }
    return $report
}

function Enter-EzVmCapacityLock {
    param([string]$Root, [ValidateRange(1, 30000)][int]$TimeoutMilliseconds = 5000)

    $paths = Get-EzVmPaths -Root $Root
    $null = Assert-EzVmStorageManagedPath -Path $paths.Locks -ContainmentRoot $paths.Runtime -SafetyRoot $paths.Root -Description 'Capacity admission lock directory'
    [void][IO.Directory]::CreateDirectory($paths.Locks)
    $null = Assert-EzVmStorageManagedPath -Path $paths.Locks -ContainmentRoot $paths.Runtime -SafetyRoot $paths.Root -Description 'Capacity admission lock directory' -RequireDirectory
    $lockPath = Join-Path $paths.Locks 'capacity-admission.lock'
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $null = Assert-EzVmStorageManagedPath -Path $lockPath -ContainmentRoot $paths.Locks -SafetyRoot $paths.Root -Description 'Capacity admission lock'
        try {
            return New-Object IO.FileStream($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        }
        catch [IO.IOException] {
            if ($clock.ElapsedMilliseconds -ge $TimeoutMilliseconds) {
                throw 'Timed out waiting for guest capacity admission. Another start or prepared-base build owns admission; retry after it completes.'
            }
            Start-Sleep -Milliseconds 25
        }
    }
}

function Get-EzVmBaseCapacityReservationPath {
    param([string]$Root)
    $paths = Get-EzVmPaths -Root $Root
    $path = Join-Path $paths.Locks 'prepared-base-capacity.json'
    $null = Assert-EzVmStorageManagedPath -Path $path -ContainmentRoot $paths.Locks -SafetyRoot $paths.Root -Description 'Prepared-base capacity reservation'
    return $path
}

function Get-EzVmBaseCapacityReservation {
    param([string]$Root)
    $path = Get-EzVmBaseCapacityReservationPath -Root $Root
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    $paths = Get-EzVmPaths -Root $Root
    $null = Assert-EzVmStorageManagedPath -Path $path -ContainmentRoot $paths.Locks -SafetyRoot $paths.Root -Description 'Prepared-base capacity reservation' -RequireFile
    $value = ConvertFrom-EzVmJsonText -Text (Read-EzVmBoundedText -Path $path -MaximumBytes 16384) -SchemaVersion 1 -Description 'Prepared-base capacity reservation'
    Assert-EzVmBaseRecipeFields -Value $value -Expected @('schemaVersion', 'buildId', 'cpus', 'memoryMiB', 'controllerPid', 'controllerStartTimeUtc', 'state', 'processPid', 'processStartTimeUtc') -Description 'Prepared-base capacity reservation'
    if ($value.buildId -isnot [string] -or $value.buildId -cnotmatch '^[a-f0-9]{32}$') { throw 'Invalid prepared-base reservation identity.' }
    Assert-EzVmRuntimeInteger -Value $value.cpus -Minimum 1 -Maximum 32 -Description 'Prepared-base reserved CPUs'
    Assert-EzVmRuntimeInteger -Value $value.memoryMiB -Minimum 1024 -Maximum 65536 -Description 'Prepared-base reserved memory'
    Assert-EzVmRuntimeInteger -Value $value.controllerPid -Minimum 1 -Maximum 2147483647 -Description 'Prepared-base controller PID'
    Assert-EzVmRuntimeInteger -Value $value.processPid -Minimum 0 -Maximum 2147483647 -Description 'Prepared-base process PID'
    if ($value.state -isnot [string] -or $value.state -cnotin @('RESERVED', 'LAUNCHING', 'RUNNING', 'UNCERTAIN')) { throw 'Invalid prepared-base reservation state.' }
    foreach ($timestamp in @($value.controllerStartTimeUtc, $value.processStartTimeUtc)) {
        if ($timestamp -isnot [string] -or $timestamp.Length -gt 64) { throw 'Invalid prepared-base process timestamp.' }
    }
    if ($value.controllerStartTimeUtc.Length -eq 0 -or ($value.processPid -gt 0 -and $value.processStartTimeUtc.Length -eq 0)) { throw 'Missing prepared-base process creation evidence.' }
    return $value
}

function Enter-EzVmBaseCapacityReservation {
    param(
        [string]$Root,
        [Parameter(Mandatory = $true)][string]$BuildId,
        [ValidateRange(1, 32)][int]$Cpus,
        [ValidateRange(1024, 65536)][int]$MemoryMiB,
        [scriptblock]$ProcessProvider
    )
    if ($BuildId -cnotmatch '^[a-f0-9]{32}$') { throw 'Invalid prepared-base reservation build ID.' }
    $lock = Enter-EzVmCapacityLock -Root $Root
    $handedOff = $false
    try {
        $report = Get-EzVmCapacityReport -Root $Root -ProcessProvider $ProcessProvider
        if ($report.status -ceq 'unknown') {
            throw 'Prepared-base admission refused: existing instance or builder ownership is ambiguous. Preserve the reservation and reconcile ownership before retrying.'
        }
        if (($report.assigned.guests + 1) -gt $report.limits.guests -or
            ($report.assigned.cpus + $Cpus) -gt $report.limits.cpus -or
            ($report.assigned.memoryMiB + $MemoryMiB) -gt $report.limits.memoryMiB) {
            throw "Prepared-base capacity would be exceeded by one guest, $Cpus vCPUs and $MemoryMiB MiB. Stop an unused guest or deliberately review the root capacity policy."
        }
        $path = Get-EzVmBaseCapacityReservationPath -Root $Root
        if (Test-Path -LiteralPath $path) { throw 'A prepared-base reservation already exists; it must not be replaced.' }
        $controller = [Diagnostics.Process]::GetCurrentProcess()
        try { $controllerStart = $controller.StartTime.ToUniversalTime().ToString('o') }
        finally { $controller.Dispose() }
        $record = [pscustomobject][ordered]@{
            schemaVersion = 1; buildId = $BuildId; cpus = $Cpus; memoryMiB = $MemoryMiB
            controllerPid = $PID; controllerStartTimeUtc = $controllerStart; state = 'RESERVED'
            processPid = 0; processStartTimeUtc = ''
        }
        Write-EzVmJson -Path $path -Value $record -SchemaVersion 1
        $lease = [pscustomobject]@{
            Root = $Root; Path = $path; Record = $record; Lock = $lock
            LaunchAttempted = $false; ExitProven = $false
        }
        $handedOff = $true
        return $lease
    }
    finally { if (-not $handedOff) { $lock.Dispose() } }
}

function Set-EzVmBaseCapacityReservationState {
    param(
        [Parameter(Mandatory = $true)][object]$Reservation,
        [ValidateSet('LAUNCHING', 'RUNNING', 'UNCERTAIN')][string]$State,
        [AllowNull()][Diagnostics.Process]$Process = $null
    )
    if ($null -eq $Reservation.Lock) { throw 'Prepared-base capacity ownership is no longer held.' }
    $current = Get-EzVmBaseCapacityReservation -Root $Reservation.Root
    if ($null -eq $current -or ($current | ConvertTo-Json -Compress) -cne ($Reservation.Record | ConvertTo-Json -Compress)) {
        throw 'Prepared-base reservation changed; refusing to overwrite ownership evidence.'
    }
    $Reservation.Record.state = $State
    if ($null -ne $Process) {
        $null = $Process.Handle
        $Reservation.Record.processPid = $Process.Id
        $Reservation.Record.processStartTimeUtc = $Process.StartTime.ToUniversalTime().ToString('o')
    }
    Write-EzVmJson -Path $Reservation.Path -Value $Reservation.Record -SchemaVersion 1
}

function Exit-EzVmBaseCapacityReservation {
    param([AllowNull()][object]$Reservation)
    if ($null -eq $Reservation -or $null -eq $Reservation.Lock) { return }
    try {
        if (-not $Reservation.LaunchAttempted -or $Reservation.ExitProven) {
            $current = Get-EzVmBaseCapacityReservation -Root $Reservation.Root
            if ($null -eq $current -or ($current | ConvertTo-Json -Compress) -cne ($Reservation.Record | ConvertTo-Json -Compress)) {
                throw 'Prepared-base reservation changed; capacity evidence was preserved.'
            }
            [IO.File]::Delete($Reservation.Path)
        }
        else {
            try { Set-EzVmBaseCapacityReservationState -Reservation $Reservation -State UNCERTAIN }
            catch { }
            Write-Warning ('Prepared-base process exit is unproved. Capacity remains reserved at ' + $Reservation.Path + '; no further guest may start until ownership is reconciled.')
        }
    }
    finally {
        $Reservation.Lock.Dispose()
        $Reservation.Lock = $null
    }
}
