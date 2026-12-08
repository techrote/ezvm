# Workstation lifecycle correction

## Why this source is included

A captured PowerShell command can return while a long-lived child still owns an
inherited capture handle. The command reader then waits for EOF until the child
exits. [Issue #44](https://github.com/techrote/ezvm/issues/44) records a Windows
negative control for this mechanism and its scoped software correction in
[PR #45](https://github.com/techrote/ezvm/pull/45). This affects a workstation
controller that captures the output of a command which starts QEMU.

This change selectively incorporates the implementation and executable controls
from donor commit `8d4bacbe74e8c4d83d3cec9845e8a6026c62fd46`. It does not import
that branch's programme status or acceptance claims. The host's default WHPX
policy and the workstation candidate's explicit `tcg,thread=single` selection
are preserved.

## Executable boundary

The source-bound `RuntimeProcess.cs` helper uses Windows `CreateProcessW` with
an explicit three-handle allowlist: read-only NUL stdin and distinct new stdout
and stderr log files. It retains no caller capture pipe or draining thread.
Argument quoting, exact executable, creation-time identity, normal Windows job
containment and the pre/post-publication storage ownership boundary remain
binding. Existing log files are refused. No service or installed helper binary
is required; PowerShell compiles the tracked source in memory.

The donor also accounts QMP phases against one outer monotonic budget, begins
startup timing before native launch, rechecks identity and time before RUNNING,
and includes powerdown in the stop budget. Published STARTING or STOPPING
ownership survives timeout. It does not force-kill a published guest.

The retained inner response-reader loop still uses a UTC deadline within its
allocated remaining budget. The outer stopwatch rejects late successful results;
host clock adjustments inside that reader are not covered by the donor's
executed controls. The imported source is not represented as hard real time.

## Provenance and observed qualification

| Component | Included source |
|---|---|
| Runtime implementation | PR #45 patch applied to PR #61; the only difference from donor Runtime.ps1 is retained single-thread TCG |
| Native helper | Exact donor `src/EzVm/RuntimeProcess.cs` |
| Native and deterministic controls | Exact donor `tests/Dash08Lifecycle.Tests.ps1` and its three fixtures |
| Reproduction | Exact donor `scripts/Invoke-Dash08Qualification.ps1` and dedicated lifecycle workflow |

The donor's exact-head
[Windows lifecycle run 38985065979](https://github.com/techrote/ezvm/actions/runs/38985065979)
completed successfully on commit `8d4bacbe74e8c4d83d3cec9845e8a6026c62fd46`.
Both actual engine lanes report 11 software passes and zero failures. Their
delayed-QMP cases measured 1,508 ms and 1,501 ms for the 1,500 ms operation bound,
rather than renewing a full budget for each phase. These are existing donor
results, not results for the cumulative workstation candidate.

The donor's [core run 38985065988](https://github.com/techrote/ezvm/actions/runs/38985065988)
also completed successfully. Its
[real-release run 38985066027](https://github.com/techrote/ezvm/actions/runs/38985066027)
completed with failure. Native fixture qualification does not establish guest
readiness or complete release qualification.

## Required current-candidate evidence

Run `scripts/Invoke-Dash08Qualification.ps1` from a clean exact Windows x64
checkout in Windows PowerShell 5.1 and the pinned PowerShell 7 runtime, then retain
the per-case receipt and source hashes. The complete first-party suite and
original real-release scenario still apply to the cumulative candidate.

The native fixtures use disposable source-built processes and loopback QMP
servers. They do not exercise an owner's hypervisor or a physical WHPX guest.
T04 remains explicitly SKIP and `originalIssueAcceptance=false` in their
receipts. [DASH-08 / #34](https://github.com/techrote/ezvm/issues/34) and its
standard-user Windows/WHPX acceptance remain open. The donor's full
[native lifecycle contract](https://github.com/techrote/ezvm/blob/8d4bacbe74e8c4d83d3cec9845e8a6026c62fd46/docs/rag/DASH-08-LIFECYCLE-CONTRACT.md)
records the API references and evidence boundaries.
