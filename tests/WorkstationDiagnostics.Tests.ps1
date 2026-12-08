Add-EzVmTest -Name 'Workstation report: bounded observations keep readiness and lifecycle separate' -ScriptBlock {
    $root = New-EzVmCheckoutFixture -Prefix 'workstation report'
    try {
        Import-Module (Join-Path $script:EzVmRepositoryRoot 'scripts/WorkstationDiagnostics.psm1') -Force
        $calls = [pscustomobject]@{ Status = 0; Diagnosis = 0 }
        $status = { param($r, $n); $calls.Status++; return [pscustomobject]@{ state = 'RUNNING'; accelerator = 'tcg' } }.GetNewClosure()
        $diagnosis = { param($r, $n); $calls.Diagnosis++; return [pscustomobject]@{ findings = @() } }.GetNewClosure()
        $registry = { param($r); foreach ($n in 1..3) { [pscustomobject]@{ name = ('fixture' + $n); cpus = 2; memoryMiB = 1024; sshPort = (22000 + $n) } } }
        $doctor = { param($r); [pscustomobject]@{ status = 'unsupported'; checks = @([pscustomobject]@{ name = 'host'; status = 'unsupported'; message = 'synthetic host'; remediation = 'fixture only' }) } }
        $report = Get-EzVmWorkstationReport -Root $root -MaximumInstances 2 -DoctorProvider $doctor -RegistryProvider $registry -StatusProvider $status -DiagnosisProvider $diagnosis -CapacityProvider { param($r); [pscustomobject]@{ status = 'observed' } }
        Assert-EzVmEqual $report.inventory.total 3
        Assert-EzVmEqual $report.inventory.displayed 2
        Assert-EzVmEqual $report.inventory.status 'bounded'
        Assert-EzVmEqual $calls.Status 2
        Assert-EzVmEqual $calls.Diagnosis 2
        Assert-EzVmEqual $report.host.whpxExecutionTested $false
        Assert-EzVmEqual $report.instances[0].lifecycle 'RUNNING'
        Assert-EzVmEqual $report.instances[0].guestReadiness 'not-probed'
        Assert-EzVmTrue (-not [IO.Directory]::Exists((Join-Path $root 'runtime')))
    }
    finally { Remove-EzVmTestDirectory $root }
}

Add-EzVmTest -Name 'Workstation report: failed inventory is visible and is not an empty healthy result' -ScriptBlock {
    $root = New-EzVmCheckoutFixture -Prefix 'workstation failed inventory'
    try {
        Import-Module (Join-Path $script:EzVmRepositoryRoot 'scripts/WorkstationDiagnostics.psm1') -Force
        $report = Get-EzVmWorkstationReport -Root $root -DoctorProvider { param($r); [pscustomobject]@{ status = 'unknown'; checks = @() } } -RegistryProvider { throw 'synthetic registry failure' } -CapacityProvider { throw 'synthetic capacity failure' }
        Assert-EzVmEqual $report.inventory.status 'failed'
        Assert-EzVmEqual $report.inventory.displayed 0
        Assert-EzVmEqual $report.capacity.status 'unknown'
        Assert-EzVmTrue ($report.inventory.message -match 'could not be reconciled')
        Assert-EzVmTrue (-not [IO.Directory]::Exists((Join-Path $root 'runtime')))
    }
    finally { Remove-EzVmTestDirectory $root }
}

Add-EzVmTest -Name 'Workstation report: HTML escapes diagnostic data and requires no external resources' -ScriptBlock {
    Import-Module (Join-Path $script:EzVmRepositoryRoot 'scripts/WorkstationDiagnostics.psm1') -Force
    $report = [pscustomobject]@{
        generatedAtUtc = 'fixture'; root = '<script>alert(1)</script>'
        host = [pscustomobject]@{ status = 'unknown'; checks = @([pscustomobject]@{ name = 'test'; status = 'unknown'; message = '<img src=x onerror=alert(1)>'; remediation = 'preserve & inspect' }) }
        inventory = [pscustomobject]@{ total = 0; displayed = 0; message = '' }
        instances = @(); capacity = [pscustomobject]@{ status = 'unknown' }; scope = 'synthetic fixture'
    }
    $html = ConvertTo-EzVmWorkstationHtml -Report $report
    Assert-EzVmTrue (-not $html.Contains('<script>'))
    Assert-EzVmTrue (-not $html.Contains('<img '))
    Assert-EzVmTrue $html.Contains('&lt;script&gt;')
    Assert-EzVmTrue $html.Contains('preserve &amp; inspect')
    Assert-EzVmTrue $html.Contains("default-src 'none'")
    Assert-EzVmTrue (-not ($html -match '<script|https?://'))
}
