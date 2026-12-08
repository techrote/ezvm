#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..')),
    [ValidateSet('Plan', 'Runtime', 'Source', 'Base')][string]$Stage = 'Plan',
    [ValidateSet('whpx', 'tcg')][string]$Accelerator = 'whpx',
    [ValidateSet('nat')][string]$NetworkPolicy,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
try {
    Import-Module (Join-Path $Root 'src/EzVm/EzVm.psd1') -Force -ErrorAction Stop
    $rootPath = Get-EzVmRoot -Path $Root
    $data = switch ($Stage) {
        'Plan' {
            [pscustomobject][ordered]@{
                stage = 'plan'; launchesGuest = $false; accelerator = $Accelerator
                doctor = Get-EzVmDoctorReport -Root $rootPath
                steps = @(
                    [pscustomobject]@{ stage = 'Runtime'; network = 'host HTTPS to reviewed artifact URLs'; command = '.\scripts\Setup-EzVmWorkstation.ps1 -Stage Runtime'; purpose = 'Verify and extract repository-local QEMU without running its installer.' },
                    [pscustomobject]@{ stage = 'Source'; network = 'host HTTPS to pinned Ubuntu source'; command = '.\scripts\Setup-EzVmWorkstation.ps1 -Stage Source'; purpose = 'Acquire the immutable reviewed cloud image.' },
                    [pscustomobject]@{ stage = 'Base'; network = 'explicit guest NAT for package provisioning'; command = '.\scripts\Setup-EzVmWorkstation.ps1 -Stage Base -NetworkPolicy nat'; purpose = 'Build and verify a new immutable coding base under WHPX.' }
                )
                note = 'Run each explicit stage after reviewing its network and host requirements. No feature enablement, elevation, model or coding agent is automatic.'
            }
        }
        'Runtime' { Install-EzVmQemuRuntime -Root $rootPath }
        'Source' { Invoke-EzVmSourceImageAcquire -Root $rootPath }
        'Base' {
            if ($NetworkPolicy -cne 'nat') { throw 'Base provisioning requires an explicit -NetworkPolicy nat choice. Review -Stage Plan first.' }
            Invoke-EzVmBaseBuild -Root $rootPath -Accelerator $Accelerator
        }
    }
    $result = [pscustomobject][ordered]@{ schemaVersion = 1; success = $true; command = ('setup ' + $Stage.ToLowerInvariant()); data = $data; error = $null }
    if ($Json) { $result | ConvertTo-Json -Depth 12 }
    else { $data | Format-List | Out-String | Write-Output }
}
catch {
    if ($Json) { [pscustomobject][ordered]@{ schemaVersion = 1; success = $false; command = ('setup ' + $Stage.ToLowerInvariant()); data = $null; error = [pscustomobject]@{ code = 'setup_failed'; message = $_.Exception.Message } } | ConvertTo-Json -Depth 5 }
    else { [Console]::Error.WriteLine($_.Exception.Message) }
    exit 1
}
