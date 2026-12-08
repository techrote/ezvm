# AGENT-COMPUTING-WORKSTATION-001 qualification protocol

## Purpose and execution scope

Advance EZVM into a portable Windows workstation for disposable development
tasks while preserving authenticated guest control, host separation, explicit
network choices, bounded resources and stopped-only storage mutation.

The work is supervised by one parent with exactly three specialist agents:
QEMU/readiness/base lifecycle; workspace/task execution; and operator/package/
Windows qualification. No owner hypervisor, external coding agent or model
account is assumed. The proposed changes remain reviewable on the integration
branch; passing software evidence does not authorize merge, tagging or release.

## Baseline and causal investigation

The integration starts at PR #61 source
`14095cb8529237416a7f2c253c301ae45cf69c6b`, based on main
`aa98d6cbe6df6b7ca27fa4050620ba776e37038d`.
It retains the tested readiness semantics and full-context timing probes.

The timing investigations in [PR #63](https://github.com/techrote/ezvm/pull/63)
and [PR #64](https://github.com/techrote/ezvm/pull/64) must be interpreted using
completed runs, not the older running-status prose. The
[main-based full run](https://github.com/techrote/ezvm/actions/runs/39952380017)
failed inside the shared 90-second create/bootstrap venv bound during first-guest
provisioning. The
[six-CPU full-context run](https://github.com/techrote/ezvm/actions/runs/39950497591)
also failed; its public evidence does not expose the encrypted inner-stage
diagnostics. Successful isolated fresh-guest experiments are not substitutes
for either full context.

The readiness change removes repeated competing SSH/identity probes while
ensurepip is running. Pending observations receive bounded quiet time while the
NoCloud listener continues to be serviced. The original parent deadline and
guest functional assertions remain authoritative. The 90-second inner timeout
gains a five-second KILL backstop for TERM-resistant descendants; neither it nor
the 110-second outer validation bound is increased.

[Readiness investigation](READINESS-WORKSTATION-001.md) records the mechanism and
its limits. [Native lifecycle investigation](LIFECYCLE-WORKSTATION-001.md)
records the selective PR #45 process-handle and monotonic-budget correction.
A hosted pass is required before attributing recovery of the original failure
to these changes. WHPX and TCG evidence must remain separate.

## Qualification matrix

| Gate | Required observation | Evidence boundary |
| --- | --- | --- |
| Repository and parser | All tracked JSON and PowerShell parse; source-only, secret-free and programme contracts hold | Actual Windows PowerShell 5.1 |
| Control plane | Full first-party suite, including ownership, capacity, generation, workspace and hostile archive cases | Windows PowerShell 5.1 and pinned PowerShell 7.6.6 |
| Native Windows lifecycle | Owned child lifetime, standard-handle containment, QMP deadlines and process identity cases | Windows execution; physical console cases remain separately marked |
| Guest helper | Input/archive validation, actual file-type rejection, quotas, receipts and recovery controls | Pinned Linux Python controls; no VM performance inference |
| Portable package | Two identical builds per Windows runtime; independent inventory/hash validation, extracted-module origin, Unicode/space paths and relocation | Exact source commit, source tree and ZIP SHA-256 |
| Complete release scenario | Original provisioning, concurrent READY guests, restart/reset/clone/export/import, security, relocation and shutdown assertions | Exact extracted package on hosted Windows with explicit TCG |
| Workstation task scenario | Real committed workspace, bounded task, artifact content proof, policy/limit refusal and safe retirement | Real guest in the package campaign; no mock substitution |
| Physical WHPX | Successful actual owner-authorized execution and the existing platform-specific checks | Remains unmeasured until separately executed |

A green job whose only action is a deferral notice is not a qualification pass.
The integration branch does not use the historical CI-PoC deferral exception.
A failed or canceled mandatory job keeps the candidate on hold.

## Reproduction

Use a clean checkout at the exact candidate commit. The primary workflows are
`.github/workflows/ci.yml`, `.github/workflows/private-acl.yml`,
`.github/workflows/dash08-lifecycle.yml`,
`.github/workflows/workstation-package.yml` and
`.github/workflows/ezvm-012-real-release.yml`.

The ordinary suite is `tests/Run-Tests.ps1`. Package construction and qualification
are explicit:

~~~powershell
$package = .\scripts\New-EzVmReleasePackage.ps1 -Edition workstation
.\scripts\Invoke-EzVmPackagedQualification.ps1 -PackagePath $package.PackagePath -ExpectedSha256 $package.PackageSha256 -ExpectedSourceCommit $package.SourceCommit -ExpectedSourceTree $package.SourceTree
~~~

Add `-RunGuestCampaign` only on a host where guest launch and the campaign's
explicit NAT provisioning are authorized. The hosted workflow supplies that
isolated test environment; it does not access the owner's hypervisor. The full
campaign executes source copied from the verified ZIP and preserves the original
assertions and deadlines. Its harness comes from the checkout but product modules
must resolve inside the extracted package.

PowerShell 7 test processes set `POWERSHELL_TELEMETRY_OPTOUT=1` before startup,
including nested package smoke processes. This is the documented runtime opt-out,
not an alteration to test outcomes.

## Evidence custody and acceptance

The package receipt records the complete source commit/tree, ZIP hash, PowerShell
version, host platform, checks and actual full-guest status. Compare the downloaded
ZIP hash to that receipt. Where PS5 and PS7 produce different ZIP bytes, use the
specific artifact whose hash is present in the successful full campaign receipt;
a common source commit alone does not prove the bytes were executed.

Source-only ZIPs contain no prepared disk, private key, controller runtime or
workspace. Toolchain and Ubuntu downloads remain pinned and independently
verified at setup. The builder records the recipe/source/toolchain provenance and
accepts finished standalone bases by content hash. This is reproducible reuse
of an accepted base, not a promise that an apt-enabled fresh rebuild has identical
filesystem bytes.

Local test subsets are development evidence only. Interrupted runs, exit 137,
unavailable execution hosts and unexecuted reconstructed source must not be
reported as completed passes. Evidence gathered before source changes is scoped
to that exact earlier source. Windows jobs establish the combined candidate's
platform compatibility.

Record final run URLs, conclusions and artifact hashes in the pull request or
external qualification receipt. Do not edit packaged documentation merely to
insert a successful run URL after the package campaign: that would create new
package bytes requiring renewed evidence. The final review should identify one
candidate commit and its exact independently checked artifact.

The task output directory is new-only; failed or interrupted work retains the
overlay and run journal. Recovery may collect a completed run but must not
silently dispatch its command again. Retiring a run proves its recorded instance
generation before stopping it. Reset requires an explicit data-discard choice.
Guest output is untrusted and remains subject to path, link, size, inventory and
hash checks before publication to the host.
