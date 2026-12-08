#requires -Version 5.1
[CmdletBinding(DefaultParameterSetName = 'Archive')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'Archive')][string]$PackagePath,
    [Parameter(Mandatory = $true, ParameterSetName = 'Archive')][string]$ExpectedSha256,
    [Parameter(ParameterSetName = 'Archive')][string]$DestinationDirectory = '',
    [Parameter(Mandatory = $true, ParameterSetName = 'Extracted')][string]$ExtractedRoot,
    [Parameter(Mandatory = $true, ParameterSetName = 'Extracted')][string]$ExpectedMetadataSha256,
    [Parameter(Mandatory = $true)][string]$ExpectedSourceCommit,
    [Parameter(Mandatory = $true)][string]$ExpectedSourceTree,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PortablePackage.psm1') -Force -ErrorAction Stop
if ($PSCmdlet.ParameterSetName -ceq 'Archive') {
    $result = Get-EzVmVerifiedPackageArchive -PackagePath $PackagePath -ExpectedSha256 $ExpectedSha256 -ExpectedSourceCommit $ExpectedSourceCommit -ExpectedSourceTree $ExpectedSourceTree -DestinationDirectory $DestinationDirectory
}
else {
    $result = Test-EzVmExtractedPackage -Root $ExtractedRoot -ExpectedMetadataSha256 $ExpectedMetadataSha256 -ExpectedSourceCommit $ExpectedSourceCommit -ExpectedSourceTree $ExpectedSourceTree
}
if ($Json) { $result | ConvertTo-Json -Depth 12 }
else { $result }
