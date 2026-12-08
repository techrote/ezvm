#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..')),
    [ValidateRange(1, 128)][int]$MaximumInstances = 32,
    [string]$HtmlPath = '',
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'WorkstationDiagnostics.psm1') -Force -ErrorAction Stop
$report = Get-EzVmWorkstationReport -Root $Root -MaximumInstances $MaximumInstances
if ($HtmlPath) {
    $path = [IO.Path]::GetFullPath($HtmlPath)
    if (-not [IO.Directory]::Exists([IO.Path]::GetDirectoryName($path))) { throw 'HTML report parent directory must already exist.' }
    $bytes = (New-Object Text.UTF8Encoding($false)).GetBytes((ConvertTo-EzVmWorkstationHtml -Report $report))
    $stream = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $stream.Write($bytes, 0, $bytes.Length) }
    finally { $stream.Dispose() }
}
if ($Json) { $report | ConvertTo-Json -Depth 12 }
else {
    Write-Output 'EZVM WORKSTATION - local observation'
    Write-Output ('Host prerequisites: ' + $report.host.status)
    Write-Output ('Instances displayed: ' + $report.inventory.displayed + ' / ' + $report.inventory.total)
    if ($report.inventory.message) { Write-Output $report.inventory.message }
    $report.instances | Select-Object name, lifecycle, cpus, memoryMiB, accelerator, sshEndpoint, guestReadiness | Format-Table -AutoSize | Out-String | Write-Output
    foreach ($check in @($report.host.checks | Where-Object { $_.status -cne 'ready' })) {
        Write-Output ('[' + $check.status + '] ' + $check.name + ': ' + $check.message)
        if ($check.remediation) { Write-Output ('  ' + $check.remediation) }
    }
    Write-Output ''
    Write-Output 'Setup preview: .\scripts\Setup-EzVmWorkstation.ps1 -Stage Plan'
    Write-Output 'Task preview:  .\workstation.ps1 plan -Spec .\my-task.json -Json'
    Write-Output 'Run a task:    .\workstation.ps1 run -Spec .\my-task.json -Json'
    Write-Output 'Instructions: docs\PORTABLE-WORKSTATION.md and docs\WORKSTATION.md'
    Write-Output $report.scope
    if ($HtmlPath) { Write-Output ('Local HTML snapshot: ' + [IO.Path]::GetFullPath($HtmlPath)) }
}
