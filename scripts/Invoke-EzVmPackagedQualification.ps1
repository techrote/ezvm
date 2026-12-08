#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$PackagePath,
    [Parameter(Mandatory = $true)][string]$ExpectedSha256,
    [Parameter(Mandatory = $true)][string]$ExpectedSourceCommit,
    [Parameter(Mandatory = $true)][string]$ExpectedSourceTree,
    [switch]$RunGuestCampaign,
    [string]$ReportPath = ''
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Import-Module (Join-Path $PSScriptRoot 'PortablePackage.psm1') -Force -ErrorAction Stop
$work = Join-Path ([IO.Path]::GetTempPath()) ('ezvm package qualification ' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($work)
$checks = New-Object 'System.Collections.Generic.List[object]'
$started = [DateTime]::UtcNow
$completed = $false
$fullGuestStatus = 'not-requested'
$platform = [Environment]::OSVersion.Platform.ToString()
$failure = ''
$taskReport = Join-Path $work 'workstation-guest-qualification.json'
$taskEvidence = $null

function Invoke-PackageControl {
    param([string]$Code, [string]$Directory)
    $executable = 'pwsh'
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        $executable = if ($PSVersionTable.PSVersion.Major -eq 5) { 'powershell.exe' } else { 'pwsh.exe' }
    }
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = Join-Path $PSHOME $executable
    $start.Arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('$ErrorActionPreference = ''Stop''; $ProgressPreference = ''SilentlyContinue''; ' + $Code))
    $start.WorkingDirectory = $Directory
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    # Package smoke is offline. PowerShell 7's own optional startup telemetry is
    # unrelated to EZVM and must not add an external request to this child.
    $start.EnvironmentVariables['POWERSHELL_TELEMETRY_OPTOUT'] = '1'
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $start
    try {
        if (-not $process.Start()) { throw 'Packaged control process did not start.' }
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(60000)) {
            $process.Kill()
            [void]$process.WaitForExit(2000)
            throw 'Packaged source smoke control exceeded its 60-second bound.'
        }
        if (-not $stdout.Wait(5000) -or -not $stderr.Wait(5000)) { throw 'Packaged control did not close its output streams.' }
        if ($process.ExitCode -ne 0) { throw ('Packaged control failed with exit ' + $process.ExitCode + ': ' + $stderr.Result) }
        return [string]$stdout.Result
    }
    finally { $process.Dispose() }
}

function Quote-PackageLiteral { param([string]$Value); return "'" + $Value.Replace("'", "''") + "'" }
function Add-PackageCheck { param([string]$Name); $checks.Add([pscustomobject]@{ name = $Name; status = 'PASS' }); Write-Host ('EZVM_WORKSTATION_PACKAGE_CHECK=' + $Name + '; status=PASS') }

try {
    $destination = Join-Path $work ('source with spaces ' + [char]0x03bb)
    $verified = Get-EzVmVerifiedPackageArchive -PackagePath $PackagePath -ExpectedSha256 $ExpectedSha256 -ExpectedSourceCommit $ExpectedSourceCommit -ExpectedSourceTree $ExpectedSourceTree -DestinationDirectory $destination
    Add-PackageCheck 'archive-exact-inventory'
    $root = $verified.extractedRoot
    $null = Test-EzVmExtractedPackage -Root $root -ExpectedMetadataSha256 $verified.metadataSha256 -ExpectedSourceCommit $ExpectedSourceCommit -ExpectedSourceTree $ExpectedSourceTree
    Add-PackageCheck 'extracted-source-content'
    $entry = Quote-PackageLiteral (Join-Path $root 'ezvm.ps1')
    $expectedModule = Quote-PackageLiteral (Join-Path $root 'src/EzVm/EzVm.psm1')
    $code = '$v = & ' + $entry + ' version -Json | ConvertFrom-Json; if (-not $v.success -or $v.data.version -cne ''0.1.0'') { throw ''Packaged version failed.'' }; $m = Get-Module EzVm; if (-not [string]::Equals([IO.Path]::GetFullPath($m.Path), [IO.Path]::GetFullPath(' + $expectedModule + '), [StringComparison]::OrdinalIgnoreCase)) { throw ''Wrong module import origin.'' }; [Console]::Write($v.data.version)'
    $version = Invoke-PackageControl -Code $code -Directory $root
    if ($version -cne '0.1.0') { throw 'Packaged version output is not exact.' }
    Add-PackageCheck 'version-and-module-origin'
    $null = Invoke-PackageControl -Code ('& ' + $entry + ' help; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }') -Directory $root
    Add-PackageCheck 'core-help-without-optional-python'

    $workstation = Quote-PackageLiteral (Join-Path $root 'workstation.ps1')
    $help = Invoke-PackageControl -Code ('& ' + $workstation + ' help -Json; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }') -Directory $root
    $null = $help | ConvertFrom-Json -ErrorAction Stop
    Add-PackageCheck 'workstation-help'
    $reportScript = Quote-PackageLiteral (Join-Path $root 'scripts/Show-EzVmWorkstation.ps1')
    $report = (Invoke-PackageControl -Code ('& ' + $reportScript + ' -Json') -Directory $root) | ConvertFrom-Json -ErrorAction Stop
    if ($report.schemaVersion -ne 1 -or $report.host.whpxExecutionTested -or $report.inventory.total -ne 0) { throw 'Clean package report fabricated guest/accelerator evidence.' }
    Add-PackageCheck 'clean-operator-snapshot'
    $setupScript = Quote-PackageLiteral (Join-Path $root 'scripts/Setup-EzVmWorkstation.ps1')
    $setup = (Invoke-PackageControl -Code ('& ' + $setupScript + ' -Stage Plan -Json; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }') -Directory $root) | ConvertFrom-Json -ErrorAction Stop
    if (-not $setup.success -or $setup.data.launchesGuest) { throw 'Package setup plan is not a non-launching preview.' }
    Add-PackageCheck 'setup-preview'
    # Empty doctor write-probe directories are harmless; any generated file is
    # refused by the exact source verifier before copying into the guest campaign.
    $null = Test-EzVmExtractedPackage -Root $root -ExpectedMetadataSha256 $verified.metadataSha256 -ExpectedSourceCommit $ExpectedSourceCommit -ExpectedSourceTree $ExpectedSourceTree
    $relocated = Join-Path $work ('relocated package ' + [char]0x03c9)
    [IO.Directory]::Move($root, $relocated)
    $root = $relocated
    $entry = Quote-PackageLiteral (Join-Path $root 'ezvm.ps1')
    $relocatedVersion = (Invoke-PackageControl -Code ('& ' + $entry + ' version -Json') -Directory $root) | ConvertFrom-Json -ErrorAction Stop
    if (-not $relocatedVersion.success -or $relocatedVersion.data.version -cne '0.1.0') { throw 'Relocated package version control failed.' }
    $null = Test-EzVmExtractedPackage -Root $root -ExpectedMetadataSha256 $verified.metadataSha256 -ExpectedSourceCommit $ExpectedSourceCommit -ExpectedSourceTree $ExpectedSourceTree
    Add-PackageCheck 'cold-source-relocation'
    if ($RunGuestCampaign) {
        $fullGuestStatus = 'running'
        & (Join-Path $PSScriptRoot 'Invoke-EzVm010RealPortability.ps1') -Root $root -SecurityQualification -ReleaseQualification -PackagedSource -WorkstationQualification -WorkstationReportPath $taskReport -ExpectedSourceCommit $ExpectedSourceCommit -ExpectedSourceTree $ExpectedSourceTree -ExpectedMetadataSha256 $verified.metadataSha256
        $taskEvidence = Get-Content -LiteralPath $taskReport -Raw | ConvertFrom-Json
        if ($taskEvidence.status -cne 'PASS') { throw 'Real workstation guest evidence did not pass.' }
        Add-PackageCheck 'real-workstation-task-artifact-recovery-and-deadline'
        $fullGuestStatus = 'PASS'
        Add-PackageCheck 'original-full-release-scenario-from-package'
    }
    $completed = $true
}
catch {
    if ($fullGuestStatus -ceq 'running') { $fullGuestStatus = 'FAIL' }
    $failure = $_.Exception.Message
    throw
}
finally {
    if ($null -eq $taskEvidence -and [IO.File]::Exists($taskReport)) {
        try { $taskEvidence = Get-Content -LiteralPath $taskReport -Raw | ConvertFrom-Json }
        catch { $taskEvidence = [pscustomobject]@{ status = 'FAIL'; failure = 'Task evidence was not valid JSON.' } }
    }
    $receipt = [pscustomobject][ordered]@{
        schemaVersion = 1; sourceCommit = $ExpectedSourceCommit; sourceTree = $ExpectedSourceTree; packageSha256 = $ExpectedSha256
        powerShellVersion = $PSVersionTable.PSVersion.ToString(); hostPlatform = $platform
        startedAtUtc = $started.ToString('o'); completedAtUtc = [DateTime]::UtcNow.ToString('o')
        status = $(if ($completed) { 'PASS' } else { 'FAIL' }); checks = @($checks.ToArray())
        fullGuestCampaign = $fullGuestStatus; workstationGuestCampaign = $taskEvidence
        whpxExecution = 'SKIP: package smoke sends no guest commands; the optional full campaign explicitly uses TCG.'
        failure = $failure
    }
    if ($ReportPath) {
        $target = [IO.Path]::GetFullPath($ReportPath)
        $bytes = (New-Object Text.UTF8Encoding($false)).GetBytes(($receipt | ConvertTo-Json -Depth 20))
        $stream = [IO.File]::Open($target, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { $stream.Write($bytes, 0, $bytes.Length) }
        finally { $stream.Dispose() }
    }
    # This uniquely generated source-only smoke root contains no VM disks. The
    # original full harness owns and retains any failed guest campaign separately.
    if ($completed -and [IO.Directory]::Exists($work)) { Remove-Item -LiteralPath $work -Recurse -Force }
    elseif ([IO.Directory]::Exists($work)) { Write-Host ('EZVM_WORKSTATION_PACKAGE_EVIDENCE_RETAINED=' + $work) }
}
if ($checks.Count -eq 0) { throw 'No package controls executed.' }
Write-Host ('EZVM_WORKSTATION_PACKAGE_RESULT=PASS; checks=' + $checks.Count + '; fullGuestCampaign=' + $fullGuestStatus + '; source=' + $ExpectedSourceCommit + '; packageSha256=' + $ExpectedSha256)
return $receipt
