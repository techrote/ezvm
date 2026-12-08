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
    $overLimit = $guests -gt [long]$policy.maxRunningGuests -or
        $cpus -gt [long]$policy.maxTotalCpus -or $memoryMiB -gt [long]$policy.maxTotalMemoryMiB
    return [pscustomobject][ordered]@{
        schemaVersion = 1
        scope = 'assigned resources of managed instances in this ezvm root'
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
                throw 'Timed out waiting for guest capacity admission. Another start is publishing its process ownership; retry after it completes.'
            }
            Start-Sleep -Milliseconds 25
        }
    }
}
