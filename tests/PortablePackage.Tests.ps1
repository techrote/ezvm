function New-EzVmPortableArchiveFixture {
    param([string]$Root, [string]$Mutation = '')
    Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop
    $utf8 = New-Object Text.UTF8Encoding($false)
    $contents = [ordered]@{}
    foreach ($path in @('ezvm.ps1', 'README.md', 'THIRD-PARTY-NOTICES.md', 'src/EzVm/EzVm.psd1', 'src/EzVm/EzVm.psm1', 'config/defaults.json', 'manifests/qemu-windows.json', 'manifests/ubuntu-noble-amd64.json')) {
        $contents[$path] = $utf8.GetBytes(('synthetic source fixture: ' + $path + "`n"))
    }
    $files = @()
    foreach ($path in $contents.Keys) {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $digest = ([BitConverter]::ToString($sha.ComputeHash([byte[]]$contents[$path]))).Replace('-', '').ToLowerInvariant() }
        finally { $sha.Dispose() }
        $files += [pscustomobject][ordered]@{ path = $path; sizeBytes = [long]$contents[$path].Length; sha256 = $digest }
    }
    $metadata = [pscustomobject][ordered]@{
        schemaVersion = 1; project = 'ezvm'; version = '0.1.0'; sourceCommit = ('a' * 40); sourceTree = ('b' * 40)
        packageRoot = 'ezvm-0.1.0'; thirdPartyBinariesIncluded = $false; files = $files
    }
    if ($Mutation -ceq 'duplicate-record') { $metadata.files += $metadata.files[0] }
    if ($Mutation -ceq 'wrong-file-digest') { $metadata.files[0].sha256 = '0' * 64 }
    if ($Mutation -ceq 'string-size') { $metadata.files[0].sizeBytes = [string]$metadata.files[0].sizeBytes }
    if ($Mutation -ceq 'binary-claim') { $metadata.thirdPartyBinariesIncluded = $true }
    $metadataBytes = $utf8.GetBytes(($metadata | ConvertTo-Json -Depth 8 -Compress) + "`n")
    $zipPath = Join-Path $Root 'fixture.zip'
    $fileStream = [IO.File]::Open($zipPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    $archive = New-Object IO.Compression.ZipArchive($fileStream, [IO.Compression.ZipArchiveMode]::Create, $false)
    try {
        foreach ($path in @($contents.Keys) + @('RELEASE-METADATA.json')) {
            $compression = if ($Mutation -ceq 'forged-length') { [IO.Compression.CompressionLevel]::Optimal } else { [IO.Compression.CompressionLevel]::NoCompression }
            $entry = $archive.CreateEntry(('ezvm-0.1.0/' + $path), $compression)
            if ($Mutation -ceq 'link' -and $path -ceq 'README.md') { $entry.ExternalAttributes = -1577123840 }
            $bytes = if ($path -ceq 'RELEASE-METADATA.json') { $metadataBytes } else { $contents[$path] }
            if ($Mutation -ceq 'forged-length' -and $path -ceq 'ezvm.ps1') { $bytes = $utf8.GetBytes(('x' * 131072)) }
            $stream = $entry.Open()
            try { $stream.Write($bytes, 0, $bytes.Length) }
            finally { $stream.Dispose() }
        }
        $extraName = switch -CaseSensitive ($Mutation) {
            'traversal' { 'ezvm-0.1.0/../outside.txt' }
            'absolute' { '/outside.txt' }
            'backslash' { 'ezvm-0.1.0/docs\outside.txt' }
            'reserved' { 'ezvm-0.1.0/docs/CON.txt' }
            'case-collision' { 'ezvm-0.1.0/readme.md' }
            'unlisted' { 'ezvm-0.1.0/docs/unlisted.md' }
            'runtime' { 'ezvm-0.1.0/runtime/instance.json' }
            default { '' }
        }
        if ($extraName) { $null = $archive.CreateEntry($extraName, [IO.Compression.CompressionLevel]::NoCompression) }
    }
    finally { $archive.Dispose(); $fileStream.Dispose() }
    if ($Mutation -ceq 'forged-length') {
        # Create a real deflated stream larger than its forged central-directory
        # uncompressed length. Merely checking ZipArchiveEntry.Length is unsafe.
        $archiveBytes = [IO.File]::ReadAllBytes($zipPath)
        $patched = $false
        for ($offset = 0; $offset -le ($archiveBytes.Length - 46); $offset++) {
            if ([BitConverter]::ToUInt32($archiveBytes, $offset) -eq 0x02014b50) {
                $declared = [BitConverter]::GetBytes([uint32]$files[0].sizeBytes)
                [Array]::Copy($declared, 0, $archiveBytes, ($offset + 24), 4)
                $patched = $true
                break
            }
        }
        if (-not $patched) { throw 'Fixture did not contain a ZIP central directory.' }
        [IO.File]::WriteAllBytes($zipPath, $archiveBytes)
    }
    return [pscustomobject]@{ Path = $zipPath; Sha256 = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant(); Commit = $metadata.sourceCommit; Tree = $metadata.sourceTree }
}

Add-EzVmTest -Name 'Portable package: independent inventory verification, new-only extraction and relocation' -ScriptBlock {
    $root = New-EzVmTestDirectory -Prefix 'portable verifier'
    try {
        Import-Module (Join-Path $script:EzVmRepositoryRoot 'scripts/PortablePackage.psm1') -Force
        $fixture = New-EzVmPortableArchiveFixture -Root $root
        $destination = Join-Path $root ('path with spaces ' + [char]0x03bb)
        $result = Get-EzVmVerifiedPackageArchive -PackagePath $fixture.Path -ExpectedSha256 $fixture.Sha256 -ExpectedSourceCommit $fixture.Commit -ExpectedSourceTree $fixture.Tree -DestinationDirectory $destination
        Assert-EzVmEqual $result.fileCount 8
        Assert-EzVmTrue $result.verified
        $extracted = Test-EzVmExtractedPackage -Root $result.extractedRoot -ExpectedMetadataSha256 $result.metadataSha256 -ExpectedSourceCommit $fixture.Commit -ExpectedSourceTree $fixture.Tree
        Assert-EzVmEqual $extracted.fileCount 8
        $moved = Join-Path $root 'independently relocated root'
        [IO.Directory]::Move($result.extractedRoot, $moved)
        $null = Test-EzVmExtractedPackage -Root $moved -ExpectedMetadataSha256 $result.metadataSha256 -ExpectedSourceCommit $fixture.Commit -ExpectedSourceTree $fixture.Tree
        $null = Assert-EzVmThrows -ScriptBlock { Get-EzVmVerifiedPackageArchive -PackagePath $fixture.Path -ExpectedSha256 $fixture.Sha256 -ExpectedSourceCommit $fixture.Commit -ExpectedSourceTree $fixture.Tree -DestinationDirectory $destination } -MessagePattern 'new destination'
        Assert-EzVmTrue ([IO.File]::Exists((Join-Path $moved 'README.md')))
    }
    finally { Remove-EzVmTestDirectory $root }
}

Add-EzVmTest -Name 'Portable package: advertised hash and exact source cannot be replaced by manifest assertions' -ScriptBlock {
    $root = New-EzVmTestDirectory -Prefix 'portable trust'
    try {
        Import-Module (Join-Path $script:EzVmRepositoryRoot 'scripts/PortablePackage.psm1') -Force
        $fixture = New-EzVmPortableArchiveFixture -Root $root
        $destination = Join-Path $root 'must not appear'
        $null = Assert-EzVmThrows -ScriptBlock { Get-EzVmVerifiedPackageArchive -PackagePath $fixture.Path -ExpectedSha256 ('0' * 64) -ExpectedSourceCommit $fixture.Commit -ExpectedSourceTree $fixture.Tree -DestinationDirectory $destination } -MessagePattern 'SHA-256'
        $null = Assert-EzVmThrows -ScriptBlock { Get-EzVmVerifiedPackageArchive -PackagePath $fixture.Path -ExpectedSha256 $fixture.Sha256 -ExpectedSourceCommit ('c' * 40) -ExpectedSourceTree $fixture.Tree -DestinationDirectory $destination } -MessagePattern 'commit/tree'
        Assert-EzVmTrue (-not (Test-Path -LiteralPath $destination))
    }
    finally { Remove-EzVmTestDirectory $root }
}

foreach ($case in @(
    @{ Mutation = 'traversal'; Pattern = 'Unsafe' }, @{ Mutation = 'absolute'; Pattern = 'Unsafe' },
    @{ Mutation = 'backslash'; Pattern = 'Unsafe' }, @{ Mutation = 'reserved'; Pattern = 'Unsafe' },
    @{ Mutation = 'case-collision'; Pattern = 'duplicate|colliding' }, @{ Mutation = 'unlisted'; Pattern = 'inventory' },
    @{ Mutation = 'runtime'; Pattern = 'outside the source' }, @{ Mutation = 'link'; Pattern = 'link|non-regular' },
    @{ Mutation = 'duplicate-record'; Pattern = 'duplicate' }, @{ Mutation = 'wrong-file-digest'; Pattern = 'digest mismatch' },
    @{ Mutation = 'string-size'; Pattern = 'invalid length' }, @{ Mutation = 'binary-claim'; Pattern = 'source-only' },
    # Some .NET versions expose all inflated bytes; others clip to the forged
    # length. Both must fail before extraction (length or exact-content proof).
    @{ Mutation = 'forged-length'; Pattern = 'stream exceeded|length|corrupt|invalid|digest mismatch' }
)) {
    Add-EzVmTest -Name ('Portable package: rejects ' + $case.Mutation + ' before materializing files') -Data $case -ScriptBlock {
        param($Case)
        $root = New-EzVmTestDirectory -Prefix ('package rejection ' + $Case.Mutation)
        try {
            Import-Module (Join-Path $script:EzVmRepositoryRoot 'scripts/PortablePackage.psm1') -Force
            $fixture = New-EzVmPortableArchiveFixture -Root $root -Mutation $Case.Mutation
            $destination = Join-Path $root 'must not appear'
            $sentinel = Join-Path $root 'outside.txt'
            [IO.File]::WriteAllText($sentinel, 'preserve')
            $null = Assert-EzVmThrows -ScriptBlock { Get-EzVmVerifiedPackageArchive -PackagePath $fixture.Path -ExpectedSha256 $fixture.Sha256 -ExpectedSourceCommit $fixture.Commit -ExpectedSourceTree $fixture.Tree -DestinationDirectory $destination } -MessagePattern $Case.Pattern
            Assert-EzVmTrue (-not (Test-Path -LiteralPath $destination))
            Assert-EzVmEqual ([IO.File]::ReadAllText($sentinel)) 'preserve'
        }
        finally { Remove-EzVmTestDirectory $root }
    }
}

Add-EzVmTest -Name 'Portable package: actual stream accounting stops before consuming oversized content' -ScriptBlock {
    Import-Module (Join-Path $script:EzVmRepositoryRoot 'scripts/PortablePackage.psm1') -Force
    $module = Get-Module PortablePackage
    foreach ($mode in @('declared-length', 'absolute-ceiling')) {
        $stream = New-Object IO.MemoryStream(,(New-Object byte[] 131072))
        try {
            $observedError = & $module {
                param($InputStream, $Mode)
                try {
                    if ($Mode -ceq 'declared-length') { $null = Get-EzVmPackageStreamSha256 -Stream $InputStream -ExpectedLength 17 -MaximumBytes 1MB }
                    else { $null = Get-EzVmPackageStreamSha256 -Stream $InputStream -MaximumBytes 17 }
                    return ''
                }
                catch { return $_.Exception.Message }
            } $stream $mode
            Assert-EzVmTrue -Condition ($observedError -match 'stream exceeded')
            Assert-EzVmTrue -Condition ($stream.Position -le 65536) -Message 'The verifier must stop within one fixed-size read, not consume the unbounded stream.'
            Assert-EzVmTrue -Condition ($stream.Position -lt $stream.Length)
        }
        finally { $stream.Dispose() }
    }
}

Add-EzVmTest -Name 'Portable package: extracted source drift and inventory drift are refused independently' -ScriptBlock {
    $root = New-EzVmTestDirectory -Prefix 'extracted source drift'
    try {
        Import-Module (Join-Path $script:EzVmRepositoryRoot 'scripts/PortablePackage.psm1') -Force
        $fixture = New-EzVmPortableArchiveFixture -Root $root
        $result = Get-EzVmVerifiedPackageArchive -PackagePath $fixture.Path -ExpectedSha256 $fixture.Sha256 -ExpectedSourceCommit $fixture.Commit -ExpectedSourceTree $fixture.Tree -DestinationDirectory (Join-Path $root 'extract')
        $readme = Join-Path $result.extractedRoot 'README.md'
        [IO.File]::WriteAllText($readme, 'changed')
        $null = Assert-EzVmThrows -ScriptBlock { Test-EzVmExtractedPackage -Root $result.extractedRoot -ExpectedMetadataSha256 $result.metadataSha256 -ExpectedSourceCommit $fixture.Commit -ExpectedSourceTree $fixture.Tree } -MessagePattern 'content mismatch'
        $metadata = Join-Path $result.extractedRoot 'RELEASE-METADATA.json'
        [IO.File]::AppendAllText($metadata, ' ')
        $null = Assert-EzVmThrows -ScriptBlock { Test-EzVmExtractedPackage -Root $result.extractedRoot -ExpectedMetadataSha256 $result.metadataSha256 -ExpectedSourceCommit $fixture.Commit -ExpectedSourceTree $fixture.Tree } -MessagePattern 'metadata differs'
    }
    finally { Remove-EzVmTestDirectory $root }
}

Add-EzVmTest -Name 'Portable package: missing and additional extracted files do not pass inventory checks' -ScriptBlock {
    $root = New-EzVmTestDirectory -Prefix 'extracted exact inventory'
    try {
        Import-Module (Join-Path $script:EzVmRepositoryRoot 'scripts/PortablePackage.psm1') -Force
        $fixture = New-EzVmPortableArchiveFixture -Root $root
        $result = Get-EzVmVerifiedPackageArchive -PackagePath $fixture.Path -ExpectedSha256 $fixture.Sha256 -ExpectedSourceCommit $fixture.Commit -ExpectedSourceTree $fixture.Tree -DestinationDirectory (Join-Path $root 'extract')
        $readme = Join-Path $result.extractedRoot 'README.md'
        [IO.File]::Delete($readme)
        $null = Assert-EzVmThrows -ScriptBlock { Test-EzVmExtractedPackage -Root $result.extractedRoot -ExpectedMetadataSha256 $result.metadataSha256 -ExpectedSourceCommit $fixture.Commit -ExpectedSourceTree $fixture.Tree } -MessagePattern 'missing inventoried'
        [IO.File]::WriteAllText((Join-Path $result.extractedRoot 'unlisted.txt'), 'extra')
        $null = Assert-EzVmThrows -ScriptBlock { Test-EzVmExtractedPackage -Root $result.extractedRoot -ExpectedMetadataSha256 $result.metadataSha256 -ExpectedSourceCommit $fixture.Commit -ExpectedSourceTree $fixture.Tree } -MessagePattern 'unlisted'
    }
    finally { Remove-EzVmTestDirectory $root }
}
