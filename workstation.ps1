#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Command = 'help',
    [string]$Spec,
    [string]$RunId,
    [string]$Root = $PSScriptRoot,
    [switch]$DiscardWorkspace,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'src/EzVm/EzVm.psd1') -Force -ErrorAction Stop
try {
    $data = switch -CaseSensitive ($Command) {
        'help' {
            if ($Spec -or $RunId -or $DiscardWorkspace) { throw 'help does not accept task arguments.' }
            [pscustomobject][ordered]@{
                schemaVersion = 1
                usage = @('.\workstation.ps1 plan -Spec <task.json>', '.\workstation.ps1 run -Spec <task.json>', '.\workstation.ps1 recover -RunId <id>', '.\workstation.ps1 retire -RunId <id>', '.\workstation.ps1 reset -RunId <id> -DiscardWorkspace')
                description = 'Explicit bounded guest task, exact local Git snapshot, verified artifacts, graceful stop. No agent or model is enrolled or started automatically.'
                guide = 'docs/WORKSTATION.md'
            }
        }
        'plan' { if (-not $Spec -or $RunId -or $DiscardWorkspace) { throw 'plan requires -Spec only.' }; Get-EzVmWorkstationPlan -Root $Root -SpecPath $Spec }
        'run' { if (-not $Spec -or $RunId -or $DiscardWorkspace) { throw 'run requires -Spec only.' }; Invoke-EzVmWorkstationTask -Root $Root -SpecPath $Spec }
        'recover' { if (-not $RunId -or $Spec -or $DiscardWorkspace) { throw 'recover requires -RunId only.' }; Resume-EzVmWorkstationTask -Root $Root -RunId $RunId }
        'retire' { if (-not $RunId -or $Spec -or $DiscardWorkspace) { throw 'retire requires -RunId only.' }; Stop-EzVmWorkstationTask -Root $Root -RunId $RunId }
        'reset' { if (-not $RunId -or $Spec) { throw 'reset requires -RunId and explicit -DiscardWorkspace.' }; Reset-EzVmWorkstationTask -Root $Root -RunId $RunId -DiscardWorkspace:$DiscardWorkspace }
        default { throw 'Unknown workstation command. Run .\workstation.ps1 help.' }
    }
    $success = $true
    if ($null -ne $data.PSObject.Properties['success']) { $success = [bool]$data.success }
    $exitCode = if ($success) { 0 } else { 1 }
    if (-not $success -and $null -ne $data.PSObject.Properties['taskExitCode'] -and [int]$data.taskExitCode -gt 0 -and [int]$data.taskExitCode -le 255) { $exitCode = [int]$data.taskExitCode }
    $result = [pscustomobject]@{ schemaVersion = 1; success = $success; command = 'workstation ' + $Command; exitCode = $exitCode; data = $data; error = $null }
} catch {
    $exitCode = 1
    $message = & (Get-Module EzVm) { param($text) Protect-EzVmDiagnosticText -Text $text } $_.Exception.Message
    $result = [pscustomobject]@{ schemaVersion = 1; success = $false; command = 'workstation ' + $Command; exitCode = $exitCode; data = $null; error = [pscustomobject]@{ code = 'workstation_refused'; message = $message } }
}
if ($Json) { $result | ConvertTo-Json -Depth 30 } elseif ($null -ne $result.error) {
    [Console]::Error.WriteLine($result.error.message)
} else { $result.data | ConvertTo-Json -Depth 30 }
exit $exitCode
