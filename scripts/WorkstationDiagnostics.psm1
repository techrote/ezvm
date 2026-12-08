#requires -Version 5.1
Set-StrictMode -Version 2.0

function ConvertTo-EzVmWorkstationText {
    param([AllowNull()][object]$Value, [int]$Limit = 4096)
    $text = [regex]::Replace([string]$Value, '\x1b\[[0-?]*[ -/]*[@-~]', '')
    $text = [regex]::Replace($text, '[\x00-\x08\x0b\x0c\x0e-\x1f\x7f\u202a-\u202e\u2066-\u2069]', '')
    if ($text.Length -gt $Limit) { $text = $text.Substring(0, $Limit) + ' [truncated]' }
    return $text
}

function Get-EzVmWorkstationReport {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [ValidateRange(1, 128)][int]$MaximumInstances = 32,
        [scriptblock]$DoctorProvider, [scriptblock]$RegistryProvider,
        [scriptblock]$StatusProvider, [scriptblock]$DiagnosisProvider, [scriptblock]$CapacityProvider
    )
    $rootPath = [IO.Path]::GetFullPath($Root)
    Import-Module (Join-Path $rootPath 'src/EzVm/EzVm.psd1') -Force -ErrorAction Stop
    $rootPath = Get-EzVmRoot -Path $rootPath
    $doctor = if ($null -ne $DoctorProvider) { & $DoctorProvider $rootPath } else { Get-EzVmDoctorReport -Root $rootPath }
    $checks = @($doctor.checks | ForEach-Object { [pscustomobject][ordered]@{
        name = ConvertTo-EzVmWorkstationText $_.name 128; status = ConvertTo-EzVmWorkstationText $_.status 128
        message = ConvertTo-EzVmWorkstationText $_.message; remediation = ConvertTo-EzVmWorkstationText $_.remediation
    } })
    $inventoryStatus = 'observed'
    $inventoryMessage = ''
    $registry = @()
    try {
        $registry = @(if ($null -ne $RegistryProvider) { & $RegistryProvider $rootPath } else { Get-EzVmInstanceRegistry -Root $rootPath })
    }
    catch {
        $inventoryStatus = 'failed'
        $inventoryMessage = 'Inventory could not be reconciled. Run ezvm.ps1 list or diagnose the exact instance locally. Preserve its disks and ownership evidence.'
    }
    $instances = New-Object 'System.Collections.Generic.List[object]'
    foreach ($intent in @($registry | Select-Object -First $MaximumInstances)) {
        $name = [string]$intent.name
        $observation = $null
        $diagnosis = $null
        try {
            $observation = if ($null -ne $StatusProvider) { & $StatusProvider $rootPath $name } else { Get-EzVmManagedInstanceStatus -Root $rootPath -InstanceName $name }
            $diagnosis = if ($null -ne $DiagnosisProvider) { & $DiagnosisProvider $rootPath $name } else { Get-EzVmInstanceDiagnosis -Root $rootPath -InstanceName $name }
        }
        catch {
            $diagnosis = [pscustomobject]@{ findings = @([pscustomobject]@{
                code = 'observation_failed'; message = 'Current instance ownership could not be reconciled.'
                remediation = 'Run ezvm.ps1 diagnose for this exact name. Preserve the disk, process evidence and known-hosts records.'
            }) }
        }
        $instances.Add([pscustomobject][ordered]@{
            name = ConvertTo-EzVmWorkstationText $name 128
            lifecycle = $(if ($null -ne $observation) { [string]$observation.state } else { 'UNKNOWN' })
            cpus = [int]$intent.cpus; memoryMiB = [int]$intent.memoryMiB
            sshEndpoint = '127.0.0.1:' + [int]$intent.sshPort
            accelerator = $(if ($null -ne $observation -and $observation.accelerator) { [string]$observation.accelerator } else { 'not-running-or-unknown' })
            guestReadiness = 'not-probed'
            findings = @($diagnosis.findings | Select-Object -First 32 | ForEach-Object { [pscustomobject]@{
                code = ConvertTo-EzVmWorkstationText $_.code 128; message = ConvertTo-EzVmWorkstationText $_.message 2048
                remediation = ConvertTo-EzVmWorkstationText $_.remediation 2048
            } })
        })
    }
    if ($registry.Count -gt $MaximumInstances) {
        $inventoryStatus = 'bounded'
        $inventoryMessage = 'Only the first ' + $MaximumInstances + ' instances are displayed. Run ezvm.ps1 list for the complete registry.'
    }
    $capacity = [pscustomobject]@{ status = 'unavailable'; note = 'Capacity admission data is unavailable in this source.' }
    try {
        if ($null -ne $CapacityProvider) { $capacity = & $CapacityProvider $rootPath }
        elseif (Get-Command Get-EzVmCapacityReport -ErrorAction SilentlyContinue) { $capacity = Get-EzVmCapacityReport -Root $rootPath }
    }
    catch { $capacity = [pscustomobject]@{ status = 'unknown'; note = 'Capacity could not be reconciled. Starts remain subject to the authoritative admission gate.' } }
    return [pscustomobject][ordered]@{
        schemaVersion = 1; generatedAtUtc = [DateTime]::UtcNow.ToString('o'); root = $rootPath
        host = [pscustomobject]@{ status = [string]$doctor.status; checks = $checks; whpxExecutionTested = $false }
        inventory = [pscustomobject]@{ status = $inventoryStatus; total = $registry.Count; displayed = $instances.Count; maximum = $MaximumInstances; message = $inventoryMessage }
        instances = @($instances.ToArray()); capacity = $capacity
        scope = 'Local snapshot. No guest command, coding agent, model request, repair, reset or lifecycle action was dispatched. Doctor may create an empty runtime directory and a temporary write probe. RUNNING is process evidence; guest READY and WHPX execution are not requalified by this report.'
    }
}

function ConvertTo-EzVmWorkstationHtml {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][object]$Report)
    function Encode-Text { param([object]$Text); return [Net.WebUtility]::HtmlEncode((ConvertTo-EzVmWorkstationText $Text 16384)) }
    $builder = New-Object Text.StringBuilder
    [void]$builder.Append(@'
<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
<title>EZVM workstation snapshot</title><style>
:root{color-scheme:dark}body{margin:0;background:#10151d;color:#e5edf7;font:15px/1.55 system-ui,sans-serif}main{max-width:1200px;margin:auto;padding:34px 24px}h1{font-size:30px;margin:0}h2{font-size:19px;margin:32px 0 12px}.muted{color:#a9b7c8}.pill{display:inline-block;padding:3px 10px;border:1px solid #62778e;border-radius:20px;font-size:12px}.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(210px,1fr));gap:16px;margin-top:24px}.card{padding:18px;border:1px solid #35465b;background:#172230;border-radius:10px}.number{font-size:26px;color:#85d9ce}table{width:100%;border-collapse:collapse}td,th{text-align:left;padding:10px 12px;border-bottom:1px solid #35465b;vertical-align:top}th{color:#a9b7c8;font-weight:500}code,pre{font-family:ui-monospace,monospace;font-size:13px;overflow-wrap:anywhere}pre{white-space:pre-wrap;background:#172230;padding:16px;border-radius:8px}.checks{display:grid;gap:12px}.check{padding:14px;border-left:3px solid #cba96e;background:#172230}.ready{border-left-color:#85d9ce}details{margin:10px 0}summary{cursor:pointer}.scroll{overflow:auto}footer{margin-top:36px;border-top:1px solid #35465b;padding-top:18px;font-size:13px}
</style></head><body><main><span class="pill">LOCAL OBSERVATION</span><h1>EZVM workstation</h1>
'@)
    [void]$builder.Append('<p class="muted">' + (Encode-Text $Report.generatedAtUtc) + '<br>' + (Encode-Text $Report.root) + '</p>')
    $running = @($Report.instances | Where-Object { $_.lifecycle -ceq 'RUNNING' }).Count
    $attention = @($Report.instances | Where-Object { @($_.findings).Count -gt 0 }).Count
    [void]$builder.Append('<section class="cards"><div class="card">Host prerequisites<div class="number">' + (Encode-Text $Report.host.status) + '</div></div><div class="card">Instances displayed<div class="number">' + [int]$Report.inventory.displayed + ' / ' + [int]$Report.inventory.total + '</div></div><div class="card">Running processes<div class="number">' + $running + '</div></div><div class="card">Instances needing inspection<div class="number">' + $attention + '</div></div></section>')
    if ($Report.inventory.message) { [void]$builder.Append('<p>' + (Encode-Text $Report.inventory.message) + '</p>') }
    [void]$builder.Append('<h2>Guest inventory</h2><p class="muted">Process ownership and coding readiness are separate. This view sends no SSH commands.</p><div class="scroll"><table><thead><tr><th>Instance</th><th>Lifecycle</th><th>Resources</th><th>Accelerator</th><th>SSH endpoint</th><th>Guest readiness</th></tr></thead><tbody>')
    foreach ($instance in $Report.instances) {
        [void]$builder.Append('<tr><td>' + (Encode-Text $instance.name) + '</td><td>' + (Encode-Text $instance.lifecycle) + '</td><td>' + [int]$instance.cpus + ' vCPU / ' + [int]$instance.memoryMiB + ' MiB</td><td>' + (Encode-Text $instance.accelerator) + '</td><td><code>' + (Encode-Text $instance.sshEndpoint) + '</code></td><td>' + (Encode-Text $instance.guestReadiness) + '</td></tr>')
    }
    [void]$builder.Append('</tbody></table></div><h2>Admission capacity</h2><pre>' + (Encode-Text ($Report.capacity | ConvertTo-Json -Depth 8)) + '</pre>')
    [void]$builder.Append('<h2>Host checks</h2><div class="checks">')
    foreach ($check in $Report.host.checks) {
        $class = if ($check.status -ceq 'ready') { 'check ready' } else { 'check' }
        [void]$builder.Append('<div class="' + $class + '"><strong>' + (Encode-Text $check.name) + '</strong> <span class="muted">' + (Encode-Text $check.status) + '</span><div>' + (Encode-Text $check.message) + '</div>')
        if ($check.remediation) { [void]$builder.Append('<div class="muted">' + (Encode-Text $check.remediation) + '</div>') }
        [void]$builder.Append('</div>')
    }
    [void]$builder.Append('</div><h2>Instance findings</h2>')
    foreach ($instance in $Report.instances) {
        foreach ($finding in $instance.findings) {
            [void]$builder.Append('<details open><summary>' + (Encode-Text $instance.name) + ' / ' + (Encode-Text $finding.code) + '</summary><p>' + (Encode-Text $finding.message) + '</p><p class="muted">' + (Encode-Text $finding.remediation) + '</p></details>')
        }
    }
    [void]$builder.Append('<h2>Explicit next actions</h2><pre>.\scripts\Setup-EzVmWorkstation.ps1 -Stage Plan
.\workstation.ps1 plan -Spec .\my-task.json -Json
.\workstation.ps1 run -Spec .\my-task.json -Json
.\ezvm.ps1 diagnose &lt;instance&gt;</pre>')
    [void]$builder.Append('<footer>' + (Encode-Text $Report.scope) + '</footer></main></body></html>')
    return $builder.ToString()
}

Export-ModuleMember -Function Get-EzVmWorkstationReport, ConvertTo-EzVmWorkstationHtml
