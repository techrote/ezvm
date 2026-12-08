#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateSet(5, 7)][int]$ExpectedMajor,
    [Parameter(Mandatory = $true)][string]$OutputDirectory,
    [string]$Root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
)
$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { throw 'This qualification lane requires actual Windows execution.' }
if ($PSVersionTable.PSVersion.Major -ne $ExpectedMajor) { throw 'Package test executed under the wrong PowerShell major version.' }
if ($ExpectedMajor -eq 5 -and $PSVersionTable.PSVersion.Minor -ne 1) { throw 'The legacy public control path requires Windows PowerShell 5.1.' }
if ($ExpectedMajor -eq 7) {
    $tooling = [IO.File]::ReadAllText((Join-Path $Root 'tests/tooling.json')) | ConvertFrom-Json -ErrorAction Stop
    if ($PSVersionTable.PSVersion.ToString() -cne $tooling.powerShell7.version) { throw 'Package test did not execute under the exact pinned PowerShell 7 runtime.' }
}
$rootPath = [IO.Path]::GetFullPath($Root)
$one = Join-Path $OutputDirectory 'candidate'
$two = Join-Path ([IO.Path]::GetTempPath()) ('ezvm package repeat ' + [Guid]::NewGuid().ToString('N'))
try {
    $first = & (Join-Path $PSScriptRoot 'New-EzVmReleasePackage.ps1') -Root $rootPath -Edition workstation -OutputDirectory $one
    $second = & (Join-Path $PSScriptRoot 'New-EzVmReleasePackage.ps1') -Root $rootPath -Edition workstation -OutputDirectory $two
    if ($first.PackageSha256 -cne $second.PackageSha256) { throw 'Repeated source package construction was not byte-identical.' }
    Write-Host ('EZVM_WORKSTATION_PACKAGE_DETERMINISM=PASS; source=' + $first.SourceCommit + '; tree=' + $first.SourceTree + '; sha256=' + $first.PackageSha256)
    $receipt = & (Join-Path $PSScriptRoot 'Invoke-EzVmPackagedQualification.ps1') -PackagePath $first.PackagePath -ExpectedSha256 $first.PackageSha256 -ExpectedSourceCommit $first.SourceCommit -ExpectedSourceTree $first.SourceTree -ReportPath (Join-Path $one 'package-smoke-receipt.json')
    if ($receipt.status -cne 'PASS' -or @($receipt.checks).Count -lt 8 -or $receipt.fullGuestCampaign -cne 'not-requested') { throw 'Fast package lane did not produce its complete smoke evidence.' }
    return $first
}
finally {
    if ([IO.Directory]::Exists($two)) { Remove-Item -LiteralPath $two -Recurse -Force }
}
