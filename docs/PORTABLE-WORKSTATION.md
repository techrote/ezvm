# Portable EZVM workstation candidate

This candidate packages the Windows control plane, bounded task workflow, local
operator report, guest helper, reviewed download manifests and documentation.
It remains a candidate until the exact package's qualification receipts pass.
The released core version remains 0.1.0; a workstation ZIP does not replace the
accepted v0.1.0 release or close the separate dashboard programme.

## Open and inspect

After checking the downloaded ZIP's SHA-256 against its independently supplied
receipt, extract it to a user-writable local folder. Double-click
**000START.bat** for a local status snapshot, or run:

~~~powershell
.\scripts\Show-EzVmWorkstation.ps1
.\scripts\Show-EzVmWorkstation.ps1 -Json
.\scripts\Show-EzVmWorkstation.ps1 -HtmlPath 'C:\Reports\ezvm-snapshot.html'
~~~

The HTML is self-contained, escapes diagnostic content, has no scripts or
external resources, and refuses to overwrite an existing report. It does not
open a browser automatically. The report shows host prerequisites, each displayed
instance's process lifecycle, configured resources, accelerator, localhost SSH
endpoint, admission capacity and actionable findings. At most 32 instances are
diagnosed by default; a truncated inventory is explicit.

Process RUNNING and coding READY are separate. A status snapshot performs no
guest command or coding-readiness validation. Doctor can create an empty runtime
directory and a temporary write probe. Report generation performs no repair,
reset, launch, SSH task, model request or agent resume.

## Prepare the host and base

Use Windows 10 2004+ or Windows 11 x64, Windows PowerShell 5.1 or the supported
PowerShell 7 runtime, local storage, Windows OpenSSH Client and WHPX. The source
package includes no QEMU runtime, Ubuntu image, disk, private key or existing
workspace. Setup remains explicit and does not enable Windows features or elevate.

~~~powershell
.\scripts\Setup-EzVmWorkstation.ps1 -Stage Plan
.\scripts\Setup-EzVmWorkstation.ps1 -Stage Runtime
.\scripts\Setup-EzVmWorkstation.ps1 -Stage Source
.\scripts\Setup-EzVmWorkstation.ps1 -Stage Base -NetworkPolicy nat
~~~

Runtime verifies the existing pinned QEMU and extractor artifacts before local
extraction; Source verifies the pinned Ubuntu image. Base uses the reviewed
provisioner and requires an explicit guest NAT choice for package acquisition.
It uses WHPX by default. Explicit diagnostic TCG requires adding
-Accelerator tcg; failure never silently switches accelerators. The underlying
base-build and readiness deadlines are unchanged.

Plan is an operator preview, not permission to run the remaining stages. Read
[Getting started](GETTING-STARTED.md) and the displayed doctor remediation when a
prerequisite is missing.

## Run disposable development work

The [workstation guide](WORKSTATION.md) owns the task schema and exact network,
workspace, artifact, recovery and retirement semantics. A task names a committed
local Git source, explicit argv, resource and time ceilings, network policy and
new artifact destination. Preview before running:

~~~powershell
.\workstation.ps1 help
.\workstation.ps1 plan -Spec .\my-task.json -Json
.\workstation.ps1 run -Spec .\my-task.json -Json
~~~

The example specification and small Python example are included under examples.
Edit a task specification for your source commit and destinations. No vendor
coding agent or authenticated account is installed by this package. A task runs
only the explicit command in its reviewed specification.

Use the existing stopped-only clone, reset, export and import commands for saved
VM state. Stateful snapshots can retain credentials and workspace content.
Reset is data-discarding and returns to the instance's chosen baseline.
[Portability](PORTABILITY.md) documents the complete stopped-directory transfer
procedure; copying the source-only ZIP is distinct from copying a bootstrapped
working directory with VM state.

## Inspect package provenance

A workstation filename includes the source commit prefix:

~~~text
ezvm-workstation-0.1.0-<12-character-source-commit>.zip
~~~

RELEASE-METADATA.json records the full Git commit/tree, package edition and every
source path, byte count and SHA-256. Its qualification field explicitly requires
separate evidence. A manifest's own identity claims are not an external signature.

The independent checker runs from a trusted checkout or previously verified
tooling, not from unknown downloaded code. Supply the archive hash and exact
source identity from the independently retained build receipt:

~~~powershell
.\scripts\Test-EzVmPortablePackage.ps1 -PackagePath C:\Downloads\candidate.zip -ExpectedSha256 <archive-sha256> -ExpectedSourceCommit <full-commit> -ExpectedSourceTree <full-tree> -DestinationDirectory C:\Evaluation\new-folder -Json
~~~

It verifies every byte before extraction, rejects Windows path aliases, traversal,
case collisions, links, unlisted files, runtime/credential-like payloads and
oversized actual decompression streams. Extraction requires a new destination.
A metadata digest returned by archive verification can subsequently check the
extracted tree; matching a self-edited inventory is insufficient.

## Reproduce the qualification

From a clean tracked checkout:

~~~powershell
$package = .\scripts\New-EzVmReleasePackage.ps1 -Edition workstation
.\scripts\Invoke-EzVmPackagedQualification.ps1 -PackagePath $package.PackagePath -ExpectedSha256 $package.PackageSha256 -ExpectedSourceCommit $package.SourceCommit -ExpectedSourceTree $package.SourceTree
~~~

The fast campaign verifies the archive and extracted inventory, executes the
packaged core version/help and workstation help without optional Python, proves
the imported module comes from the extracted package, checks the operator and
setup previews, then relocates the source and verifies it again. Paths contain
spaces and Unicode. These are source/package controls, not a guest-boot PASS.

Adding -RunGuestCampaign runs the existing complete release scenario on source
copied exclusively from the verified package. It retains the original guest
resources, all scenario assertions, operation deadlines, security checks,
concurrent READY guests, restart/reset/fresh/stateful/export/import semantics,
cold VM relocation and graceful shutdown. The source checkout supplies only the
harness and independent verifier; its product modules are not injected into the
package. The existing full release CI job runs this route once, so qualification
does not duplicate two expensive guest campaigns.

The dedicated package CI matrix requires actual Windows PowerShell 5.1 and exact
pinned PowerShell 7.6.6, requires two byte-identical builds and retains the source
ZIP, checksum sidecar and machine-readable smoke receipt. The full job retains a
separate package-bound guest receipt. A smoke PASS cannot stand in for a failed
or unexecuted full campaign. Hosted TCG evidence does not establish WHPX execution
or performance. [WHPX qualification](WHPX-QUALIFICATION.md) remains separate.

The optional read-only Python dashboard source is included for continuity.
Its existing setup and observation contracts remain in [Dashboard](DASHBOARD.md);
the new package controls do not close DASH-11 physical-terminal/performance gates,
DASH-13 or the other unaccepted dashboard dependencies.
