#requires -Version 5.1
Set-StrictMode -Version 2.0

# This verifier does not import the package's executable source. A caller supplies
# the independently recorded archive hash and source identity before extraction.
function Assert-EzVmPackageRelativePath {
    param([Parameter(Mandatory = $true)][string]$Path)
    if ($Path.Length -gt 240 -or $Path -match '[\x00-\x1f<>:"\\|?*]' -or $Path.StartsWith('/')) {
        throw "Unsafe portable package path: $Path"
    }
    foreach ($part in $Path.Split('/')) {
        if ([string]::IsNullOrEmpty($part) -or $part -cin @('.', '..') -or $part -match '[. ]$' -or
            $part -match '^(?i:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)') {
            throw "Unsafe portable package path component: $Path"
        }
    }
    if ($Path -match '(?i)(^|/)(runtime|cache|artifacts|tests|\.git|\.github|__pycache__|\.env(?:\..*)?)(/|$)' -or
        $Path -match '(?i)\.(qcow2?|img|iso|vhdx?|vmdk|vdi|raw|exe|dll|msi|zip|7z|pem|key|p12|pfx|token|db|sqlite3?|pyc|log)$' -or
        $Path -match '(?i)(^|/)(id_(rsa|dsa|ecdsa|ed25519)|ssh_host_[^/]+_key)$') {
        throw "Runtime, binary or sensitive content is outside the source package contract: $Path"
    }
}

function Assert-EzVmPackagePlainPath {
    param([Parameter(Mandatory = $true)][string]$Path)
    $cursor = [IO.Path]::GetFullPath($Path)
    while ($cursor) {
        if (Test-Path -LiteralPath $cursor) {
            $item = Get-Item -LiteralPath $cursor -Force -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Package verification refuses linked or reparse-point paths: $cursor"
            }
        }
        $parent = [IO.Directory]::GetParent($cursor)
        if ($null -eq $parent) { break }
        $cursor = $parent.FullName
    }
}

function Get-EzVmPackageStreamSha256 {
    param([Parameter(Mandatory = $true)][IO.Stream]$Stream, [long]$MaximumBytes = 140MB, [long]$ExpectedLength = -1)
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try {
        $buffer = New-Object byte[] 65536
        [long]$count = 0
        while (($read = $Stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $count += $read
            if ($count -gt $MaximumBytes -or ($ExpectedLength -ge 0 -and $count -gt $ExpectedLength)) { throw 'Portable package stream exceeded its declared or bounded size.' }
            $null = $algorithm.TransformBlock($buffer, 0, $read, $buffer, 0)
        }
        if ($ExpectedLength -ge 0 -and $count -ne $ExpectedLength) { throw 'Portable package stream length differs from its declaration.' }
        $null = $algorithm.TransformFinalBlock((New-Object byte[] 0), 0, 0)
        return ([BitConverter]::ToString($algorithm.Hash)).Replace('-', '').ToLowerInvariant()
    }
    finally { $algorithm.Dispose() }
}

function Assert-EzVmPackageSourcePath {
    param([string]$Path, [string]$Edition)
    Assert-EzVmPackageRelativePath -Path $Path
    $coreFiles = @('ezvm.ps1', 'README.md', 'THIRD-PARTY-NOTICES.md')
    $allowed = ($coreFiles -ccontains $Path) -or $Path -cmatch '^(config|docs|guest|manifests|src)/'
    if ($Edition -ceq 'workstation-candidate') {
        $workstationFiles = @(
            'workstation.ps1', '000START.bat', 'dashboard.ps1',
            'dashboard/main.py', 'dashboard/config.example.json', 'dashboard/requirements.txt',
            'scripts/Show-EzVmWorkstation.ps1', 'scripts/WorkstationDiagnostics.psm1',
            'scripts/Setup-Dashboard.ps1', 'scripts/Setup-EzVmWorkstation.ps1',
            'scripts/PortablePackage.psm1', 'scripts/Test-EzVmPortablePackage.ps1'
        )
        $allowed = $allowed -or ($workstationFiles -ccontains $Path) -or
            $Path -cmatch '^dashboard/ezvm_dashboard/[^/]+\.py$' -or
            $Path -cmatch '^examples/workstation[^/]*\.(?:json|py)$'
    }
    if (-not $allowed) { throw "Source package file is outside its edition allowlist: $Path" }
}

function ConvertFrom-EzVmPackageMetadata {
    param([string]$Text, [string]$ExpectedSourceCommit, [string]$ExpectedSourceTree)
    try { $metadata = ConvertFrom-Json -InputObject $Text -ErrorAction Stop }
    catch { throw 'Portable package metadata is not valid JSON.' }
    foreach ($field in @('schemaVersion', 'project', 'version', 'sourceCommit', 'sourceTree', 'packageRoot', 'thirdPartyBinariesIncluded', 'files')) {
        if ($null -eq $metadata.PSObject.Properties[$field]) { throw "Portable package metadata omitted '$field'." }
    }
    if (($metadata.schemaVersion -isnot [int] -and $metadata.schemaVersion -isnot [long]) -or $metadata.schemaVersion -ne 1 -or
        $metadata.project -isnot [string] -or $metadata.project -cne 'ezvm' -or
        $metadata.version -isnot [string] -or $metadata.version -cnotmatch '^[0-9]+\.[0-9]+\.[0-9]+$' -or
        $metadata.sourceCommit -isnot [string] -or $metadata.sourceTree -isnot [string] -or $metadata.packageRoot -isnot [string] -or
        $metadata.thirdPartyBinariesIncluded -isnot [bool] -or $metadata.thirdPartyBinariesIncluded) {
        throw 'Portable package metadata does not satisfy the source-only schema.'
    }
    if ($metadata.sourceCommit -cne $ExpectedSourceCommit -or $metadata.sourceTree -cne $ExpectedSourceTree) {
        throw 'Portable package source commit/tree does not match the independently requested candidate.'
    }
    $edition = 'core'
    if ($null -ne $metadata.PSObject.Properties['edition']) { $edition = [string]$metadata.edition }
    if ($edition -cnotin @('core', 'workstation-candidate')) { throw 'Unsupported portable package edition.' }
    $expectedRoot = 'ezvm-' + $metadata.version
    if ($edition -ceq 'workstation-candidate') {
        $expectedRoot = 'ezvm-workstation-' + $metadata.version + '-' + $ExpectedSourceCommit.Substring(0, 12)
        if ($null -eq $metadata.PSObject.Properties['qualification'] -or $metadata.qualification -cne 'candidate-requires-exact-package-evidence') {
            throw 'Workstation candidate metadata must not imply release or accelerator qualification.'
        }
    }
    if ($metadata.packageRoot -cne $expectedRoot) { throw 'Portable package root is inconsistent with its version, edition or source identity.' }
    Assert-EzVmPackageRelativePath -Path $metadata.packageRoot
    $records = @($metadata.files)
    if ($records.Count -lt 1 -or $records.Count -gt 4096) { throw 'Portable package inventory must contain between 1 and 4096 source files.' }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    [long]$total = 0
    foreach ($record in $records) {
        foreach ($field in @('path', 'sizeBytes', 'sha256')) {
            if ($null -eq $record -or $null -eq $record.PSObject.Properties[$field]) { throw 'Portable package inventory has an incomplete file record.' }
        }
        if ($record.path -isnot [string] -or -not $seen.Add($record.path)) { throw 'Portable package inventory has a duplicate or invalid file path.' }
        Assert-EzVmPackageSourcePath -Path $record.path -Edition $edition
        if (($record.sizeBytes -isnot [int] -and $record.sizeBytes -isnot [long]) -or $record.sizeBytes -lt 0 -or $record.sizeBytes -gt 5MB -or
            $record.sha256 -isnot [string] -or $record.sha256 -cnotmatch '^[a-f0-9]{64}$') {
            throw "Portable package inventory has an invalid length or digest for '$($record.path)'."
        }
        $total += [long]$record.sizeBytes
        if ($total -gt 128MB) { throw 'Portable source package exceeds its 128 MiB uncompressed ceiling.' }
    }
    $required = @('ezvm.ps1', 'README.md', 'THIRD-PARTY-NOTICES.md', 'src/EzVm/EzVm.psd1', 'src/EzVm/EzVm.psm1', 'config/defaults.json', 'manifests/qemu-windows.json', 'manifests/ubuntu-noble-amd64.json')
    if ($edition -ceq 'workstation-candidate') {
        $required += @('workstation.ps1', '000START.bat', 'src/EzVm/Workstation.ps1', 'guest/workstation_runner.py', 'examples/workstation-task.json', 'docs/WORKSTATION.md', 'scripts/Show-EzVmWorkstation.ps1', 'scripts/WorkstationDiagnostics.psm1', 'scripts/Setup-EzVmWorkstation.ps1', 'scripts/Test-EzVmPortablePackage.ps1', 'scripts/PortablePackage.psm1')
    }
    foreach ($path in $required) {
        if (-not $seen.Contains($path) -or @($records | Where-Object { $_.path -ceq $path }).Count -ne 1) { throw "Portable package omitted required source '$path'." }
    }
    return $metadata
}

function Get-EzVmVerifiedPackageArchive {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$PackagePath,
        [Parameter(Mandatory = $true)][ValidatePattern('^[a-f0-9]{64}$')][string]$ExpectedSha256,
        [Parameter(Mandatory = $true)][ValidatePattern('^[a-f0-9]{40}$')][string]$ExpectedSourceCommit,
        [Parameter(Mandatory = $true)][ValidatePattern('^[a-f0-9]{40}$')][string]$ExpectedSourceTree,
        [AllowEmptyString()][string]$DestinationDirectory = ''
    )
    $package = [IO.Path]::GetFullPath($PackagePath)
    Assert-EzVmPackagePlainPath -Path $package
    if (-not [IO.File]::Exists($package)) { throw 'Portable package archive does not exist.' }
    Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop
    $file = [IO.File]::Open($package, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    $archive = $null
    $destination = ''
    $createdDestination = $false
    try {
        if ($file.Length -gt 140MB) { throw 'Portable source archive exceeds its 140 MiB size ceiling.' }
        $digest = Get-EzVmPackageStreamSha256 -Stream $file
        if ($digest -cne $ExpectedSha256) { throw 'Portable package SHA-256 does not match the independently recorded archive.' }
        $file.Position = 0
        $archive = New-Object IO.Compression.ZipArchive($file, [IO.Compression.ZipArchiveMode]::Read, $true)
        if ($archive.Entries.Count -lt 2 -or $archive.Entries.Count -gt 4097) { throw 'Portable archive entry count is outside the bounded source contract.' }
        $entries = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::OrdinalIgnoreCase)
        [long]$totalBytes = 0
        foreach ($entry in $archive.Entries) {
            Assert-EzVmPackageRelativePath -Path $entry.FullName
            if ($entries.ContainsKey($entry.FullName)) { throw 'Portable archive contains duplicate or case-colliding entries.' }
            # A ZIP may encode Unix links or Windows reparse points even if its name is ordinary.
            $attributes = [uint32]([long]$entry.ExternalAttributes -band 0xffffffffL)
            $unixType = ($attributes -shr 16) -band 0xf000
            if (($unixType -ne 0 -and $unixType -ne 0x8000) -or ($attributes -band 0x400) -ne 0) {
                throw 'Portable source archive contains a link or non-regular entry.'
            }
            if ($entry.Length -lt 0 -or $entry.Length -gt 5MB) { throw 'Portable archive entry exceeds the 5 MiB source-file ceiling.' }
            $totalBytes += $entry.Length
            if ($totalBytes -gt 132MB) { throw 'Portable source archive exceeds the uncompressed ceiling.' }
            $entries.Add($entry.FullName, $entry)
        }
        $metadataEntries = @($archive.Entries | Where-Object { $_.FullName -cmatch '^[^/]+/RELEASE-METADATA\.json$' })
        if ($metadataEntries.Count -ne 1) { throw 'Portable archive must contain exactly one release metadata document.' }
        $metadataEntry = $metadataEntries[0]
        $metadataStream = $metadataEntry.Open()
        try {
            $buffer = New-Object IO.MemoryStream
            try {
                $chunk = New-Object byte[] 65536
                while (($read = $metadataStream.Read($chunk, 0, $chunk.Length)) -gt 0) {
                    if (($buffer.Length + $read) -gt $metadataEntry.Length -or ($buffer.Length + $read) -gt 5MB) { throw 'Portable metadata stream exceeds its bounded declared size.' }
                    $buffer.Write($chunk, 0, $read)
                }
                if ($buffer.Length -ne $metadataEntry.Length) { throw 'Portable metadata stream length mismatch.' }
                $metadataBytes = $buffer.ToArray()
            }
            finally { $buffer.Dispose() }
        }
        finally { $metadataStream.Dispose() }
        $utf8 = New-Object Text.UTF8Encoding($false, $true)
        $metadata = ConvertFrom-EzVmPackageMetadata -Text $utf8.GetString($metadataBytes) -ExpectedSourceCommit $ExpectedSourceCommit -ExpectedSourceTree $ExpectedSourceTree
        $metadataMemory = New-Object IO.MemoryStream(,$metadataBytes)
        try { $metadataSha256 = Get-EzVmPackageStreamSha256 -Stream $metadataMemory }
        finally { $metadataMemory.Dispose() }
        if ($metadataEntry.FullName -cne ($metadata.packageRoot + '/RELEASE-METADATA.json')) { throw 'Portable metadata is outside its declared package root.' }
        if ($archive.Entries.Count -ne (@($metadata.files).Count + 1)) { throw 'Portable archive has files missing from, or additional to, its exact inventory.' }
        foreach ($record in $metadata.files) {
            $name = $metadata.packageRoot + '/' + $record.path
            if (-not $entries.ContainsKey($name)) { throw "Portable archive is missing '$($record.path)'." }
            $entry = $entries[$name]
            if ($entry.FullName -cne $name -or $entry.Length -ne $record.sizeBytes) { throw "Portable archive path or size mismatch: $($record.path)" }
            $stream = $entry.Open()
            try { $observed = Get-EzVmPackageStreamSha256 -Stream $stream -MaximumBytes 5MB -ExpectedLength $entry.Length }
            finally { $stream.Dispose() }
            if ($observed -cne $record.sha256) { throw "Portable archive content digest mismatch: $($record.path)" }
        }
        if ($DestinationDirectory) {
            $destination = [IO.Path]::GetFullPath($DestinationDirectory)
            Assert-EzVmPackagePlainPath -Path $destination
            if (Test-Path -LiteralPath $destination) { throw 'Portable package extraction requires a new destination; existing data is preserved.' }
            $parent = [IO.Path]::GetDirectoryName($destination)
            if (-not [IO.Directory]::Exists($parent)) { throw 'Portable extraction parent directory must already exist.' }
            [void][IO.Directory]::CreateDirectory($destination)
            $createdDestination = $true
            # Only verified entries are materialized. No general-purpose ZIP extractor is used.
            foreach ($entry in $archive.Entries) {
                $target = Join-Path $destination $entry.FullName.Replace('/', [IO.Path]::DirectorySeparatorChar)
                [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
                Assert-EzVmPackagePlainPath -Path $target
                $inputStream = $entry.Open()
                try {
                    $outputStream = [IO.File]::Open($target, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                    try {
                        $chunk = New-Object byte[] 65536
                        [long]$written = 0
                        while (($read = $inputStream.Read($chunk, 0, $chunk.Length)) -gt 0) {
                            $written += $read
                            if ($written -gt $entry.Length -or $written -gt 5MB) { throw 'Portable extraction stream exceeded its bounded declared size.' }
                            $outputStream.Write($chunk, 0, $read)
                        }
                        if ($written -ne $entry.Length) { throw 'Portable extraction stream length mismatch.' }
                        $outputStream.Flush()
                    }
                    finally { $outputStream.Dispose() }
                }
                finally { $inputStream.Dispose() }
            }
        }
        return [pscustomobject][ordered]@{
            schemaVersion = 1; verified = $true; sourceCommit = $ExpectedSourceCommit; sourceTree = $ExpectedSourceTree
            packageSha256 = $digest; metadataSha256 = $metadataSha256; packageRoot = $metadata.packageRoot
            fileCount = @($metadata.files).Count; sourceBytes = $totalBytes; metadata = $metadata
            extractedRoot = $(if ($destination) { Join-Path $destination $metadata.packageRoot } else { '' })
        }
    }
    catch {
        # Preserve any partially extracted bytes for diagnosis; never recurse over a user path.
        if ($createdDestination) { throw ('Portable extraction failed; partial source retained at ' + $destination + '. ' + $_.Exception.Message) }
        throw
    }
    finally {
        if ($null -ne $archive) { $archive.Dispose() }
        $file.Dispose()
    }
}

function Test-EzVmExtractedPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][ValidatePattern('^[a-f0-9]{64}$')][string]$ExpectedMetadataSha256,
        [Parameter(Mandatory = $true)][ValidatePattern('^[a-f0-9]{40}$')][string]$ExpectedSourceCommit,
        [Parameter(Mandatory = $true)][ValidatePattern('^[a-f0-9]{40}$')][string]$ExpectedSourceTree
    )
    $rootPath = [IO.Path]::GetFullPath($Root)
    Assert-EzVmPackagePlainPath -Path $rootPath
    if (-not [IO.Directory]::Exists($rootPath)) { throw 'Extracted package root does not exist.' }
    $metadataPath = Join-Path $rootPath 'RELEASE-METADATA.json'
    Assert-EzVmPackagePlainPath -Path $metadataPath
    $metadataStream = [IO.File]::Open($metadataPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        if ($metadataStream.Length -gt 5MB) { throw 'Extracted package metadata exceeds its bounded size.' }
        if ((Get-EzVmPackageStreamSha256 -Stream $metadataStream) -cne $ExpectedMetadataSha256) { throw 'Extracted package metadata differs from the previously verified archive.' }
        $metadataStream.Position = 0
        $reader = New-Object IO.StreamReader($metadataStream, (New-Object Text.UTF8Encoding($false, $true)), $false, 4096, $true)
        try { $text = $reader.ReadToEnd() }
        finally { $reader.Dispose() }
        $metadata = ConvertFrom-EzVmPackageMetadata -Text $text -ExpectedSourceCommit $ExpectedSourceCommit -ExpectedSourceTree $ExpectedSourceTree
    }
    finally { $metadataStream.Dispose() }
    $expected = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($record in $metadata.files) { $expected.Add($record.path, $record) }
    $queue = New-Object 'System.Collections.Generic.Queue[string]'
    $queue.Enqueue($rootPath)
    $count = 0
    $visited = 0
    while ($queue.Count -gt 0) {
        $directory = $queue.Dequeue()
        foreach ($entry in [IO.Directory]::EnumerateFileSystemEntries($directory)) {
            if (++$visited -gt 8192) { throw 'Extracted package has too many filesystem entries.' }
            Assert-EzVmPackagePlainPath -Path $entry
            if ([IO.Directory]::Exists($entry)) { $queue.Enqueue($entry); continue }
            $relative = $entry.Substring($rootPath.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar).Length + 1).Replace('\', '/')
            if ($relative -ceq 'RELEASE-METADATA.json') { continue }
            if (-not $expected.ContainsKey($relative)) { throw "Extracted package contains an unlisted file: $relative" }
            $record = $expected[$relative]
            if ($relative -cne $record.path) { throw 'Extracted package path casing differs from its inventory.' }
            $stream = [IO.File]::Open($entry, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
            try {
                if ($stream.Length -ne $record.sizeBytes -or (Get-EzVmPackageStreamSha256 -Stream $stream -MaximumBytes 5MB -ExpectedLength $record.sizeBytes) -cne $record.sha256) { throw "Extracted package content mismatch: $relative" }
            }
            finally { $stream.Dispose() }
            $count++
        }
    }
    if ($count -ne $expected.Count) { throw 'Extracted package is missing inventoried source files.' }
    return [pscustomobject][ordered]@{ schemaVersion = 1; verified = $true; sourceCommit = $ExpectedSourceCommit; sourceTree = $ExpectedSourceTree; metadataSha256 = $ExpectedMetadataSha256; fileCount = $count; root = $rootPath; metadata = $metadata }
}

Export-ModuleMember -Function Get-EzVmVerifiedPackageArchive, Test-EzVmExtractedPackage
