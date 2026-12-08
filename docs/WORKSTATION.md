# Disposable workstation tasks

The workstation command creates a new VM from a managed prepared base, provisions
an exact local Git commit, runs one explicitly chosen command with independent
guest limits, retrieves selected artifacts, and gracefully stops the VM. The
stopped overlay remains available until an operator explicitly resets it.

This interface never enrolls an account, imports an agent credential, selects a
model, or launches a coding agent by itself. An operator may explicitly choose
an installed tool in the task's argv after reviewing its network and resource
policy. No host folder is mounted into the guest.

## Setup and a first task

Use the normal EZVM doctor, bootstrap and prepared-base workflow described in the
[README](../README.md). Run the workstation from a portable workstation package
or a matching repository checkout. Windows PowerShell 5.1 remains supported;
the maintained PowerShell 7 lane is pinned by the release workflow. Host Git must
support --no-lazy-fetch; an older Git fails explicitly rather than enabling
implicit remote access. Guest tasks require Python 3.11 or later and systemd
with cgroup v2 CPU, memory and process controllers.

Copy examples/workstation-task.json to an operator-owned location. Set repository
to the absolute path of a local source repository. Set revision to a full
lowercase commit ID from git rev-parse HEAD. Choose a new instanceName, a new
outputDirectory whose parent already exists, and an explicit argv. Paths in the
specification resolve relative to the specification file. The example's zero
commit ID is a deliberate placeholder and must be replaced.

~~~powershell
.\workstation.ps1 help -Json
.\workstation.ps1 plan -Spec C:\Tasks\example.json -Json
.\workstation.ps1 run -Spec C:\Tasks\example.json -Json
~~~

The bundled example invokes Python on examples/workstation_example.py from the
chosen source commit and retrieves workstation-result.json. Select the exact
commit containing that file. When using another repository, replace argv and
artifacts with that project's commands and outputs.

Review the plan before run: source commit, file count and bytes, VM resources,
networkPolicy, command tokens, output destination and completion policy are
visible. Planning invokes local Git metadata builtins, but creates no VM,
runtime directory, account, or background job. Run creates a new instance;
reusing an existing instance name is refused.

## Source snapshot and safe cloning

Only committed regular files from the exact revision enter the workspace.
Uncommitted edits, untracked files, Git configuration, hooks and credential
stores are excluded. Symlinks, submodules, Windows device names, traversal and
case-colliding paths are refused. Git LFS pointers remain pointers; no hydration,
checkout filters, credential helpers or hooks run.

Git replacement refs are disabled. Git child processes discard inherited GIT_
environment overrides, disable lazy fetching and deny all transports. Missing
local objects fail instead of accessing a promisor remote. Source inspection
has a deadline and byte cap.

The input archive is verified against the raw pinned tree before VM creation:
every regular file must have its exact Git blob hash, length and executable
mode; all files must be present and no extra file is allowed. Both committed
attributes and .git/info/attributes can affect git archive. export-ignore or
export-subst transformations therefore produce an explicit refusal when they
change the pinned inventory or bytes. Remove the transformation for this task
or use a dedicated commit without it. The workflow never silently substitutes
the transformed archive for the requested commit.

The snapshot is bounded by inputBytes and 10,000 archive entries. Repository
content is executed only inside the guest. The task's source tree remains
ordinary mutable guest files; its original sourceCommit and input SHA-256 are
recorded with the result.

## Task isolation and explicit networking

networkPolicy is mandatory. offline gives the task a private network namespace
with no external network. nat permits the task to use the VM's existing QEMU
user-mode NAT. VM bootstrap, authentication and file transfer still use the
normal guest NAT and a host loopback SSH forward under either task policy.
offline is a task namespace policy, not a VM boot-network policy.

SSH retains managed guest identity, controller-key authentication and known-host
verification. The task runs under a dedicated locked ezvm-task system UID, separate from
coder and root, with no supplementary group or sudo authority. Its home view
is hidden, other users' processes are hidden, and only the task workspace is
bound at /workspace. The system is read-only, capabilities are empty, new
privileges are forbidden, devices and temporary files are private, and the
system manager and D-Bus control sockets are inaccessible.
The task cannot use the control session's unrestricted sudo path or traverse
coder peers' /proc roots to modify the controller home. The coder supervisor
keeps its helper, journal, logs and receipts outside the task workspace.
A bounded privileged ownership pass hands the validated workspace to the task
UID before dispatch and restores ownership only after proven cgroup cleanup.
That pass first validates the complete inventory, capped at 10,000 entries,
and refuses links or nonregular files before changing any ownership. A task
that generates unsupported entries is retained for explicit inspection. A base
already containing the reserved ezvm-task account is refused. No host
private key is copied into the guest.

A systemd transient service owns the hard runtime deadline and all descendants
independently of the SSH session. KillMode=control-group, a bounded stop grace
and SIGKILL escalation prevent a task child surviving merely by detaching from
its parent. A missing systemd/cgroup capability is a refusal; there is no
unbounded process fallback.

Limits are explicit: task wall time, memory, CPU quota, process count, single-file
size, combined stdout/stderr, total artifacts, input bytes and VM CPU/RAM.
Task memory leaves at least 256 MiB for guest control and task CPU quota cannot
exceed VM CPUs. The VM root's aggregate capacity policy also governs ordinary
starts. CPU quota is a ceiling, not a performance promise; hosted TCG and WHPX
remain distinct qualification environments.

These protections do not attest against a compromised guest kernel or guest
root. Raw interactive SSH and explicit sensitive snapshots retain their existing
powerful semantics. Do not use them to alter an active task's supervisor state.

## Results and retained state

A completed run publishes a new host output directory containing receipt.json,
stdout.txt, stderr.txt and files/ followed by the requested relative artifact
paths. Output cannot be written inside the EZVM bundle or input repository.
Existing output is never overwritten.

Each requested artifact must be a regular file with one link. Symlinks,
hard links, FIFOs, devices, oversized files and unsafe paths are refused.
The guest records per-file SHA-256 digests, exact identity, commit, input and
canonical-job digests, exit code, network policy and verified task cleanup.
Host extraction checks those identities, inventory, exact path casing,
per-file hashes, separate artifact/log budgets and archive SHA-256 before an
atomic directory publication.

A success result requires exit code zero, no output overflow, verified service
cleanup, and every requested artifact. A missing artifact changes success to
artifact-failed. Other task failures still retrieve bounded diagnostics and
stop the VM where the evidence allows it. The CLI returns nonzero; a positive
task exit code from 1 through 255 is preserved. stdout/stderr are saved privately
and are not automatically echoed into operator logs. Treat raw task output and
stateful exports as potentially sensitive.

Each run has a random 32-character lowercase runId. Its private journal lives at
runtime/workstation/RUNID/journal.json. Journal stages record creation, READY,
dispatch, collection and stop, including the precise VM identity generation.

## Recovery, retirement and reset

~~~powershell
.\workstation.ps1 recover -RunId RUNID -Json
.\workstation.ps1 retire -RunId RUNID -Json
.\workstation.ps1 reset -RunId RUNID -DiscardWorkspace -Json
~~~

recover inspects the recorded task and retrieves its existing result. It never
replays argv. A recorded dispatch without a surviving supervisor result is
indeterminate even when the service has stopped; it is never invented as a
success. If the task is still active, the command returns a reconciliation
state and leaves the workspace intact. For a collected run it repeats only the
generation-fenced graceful stop.

retire gracefully stops the recorded VM and retains its disk. It does not
pretend uncollected work was retrieved. reset requires successful collection,
a recorded stopped state and the explicit DiscardWorkspace switch. Reset
checks the expected generation under the core lifecycle lock before changing
storage, then rotates the identity. The old run can no longer control that VM.

If a transport, READY, identity or shutdown failure prevents a proven result,
the run throws a held-state error containing runId and retains the journal,
disk and partial evidence. Inspect the managed status and journal. Do not
blindly rerun the same command under a fresh instance name if duplicate effects
would matter.

There is an intentionally conservative crash window: if output was atomically
published but the journal's collection update was not persisted, recover will
refuse the existing output directory. Preserve both the output and run evidence
for explicit reconciliation; the command neither overwrites output nor assumes
publication completed correctly. A partial archive or extraction staging
directory is similarly preserved and refused on retry.

## Existing snapshot and portability workflows

Use the existing snapshot, export, import and reset commands from the main EZVM
CLI after the VM is positively identified and proven stopped. These preserve
the one-level managed-base/overlay model, immutable dependent bases, relocation
checks, destination refusal and sensitive-state labeling. A task output bundle
is a bounded artifact collection, not a full VM export. No live disk is copied
or reset by workstation commands.

The [storage contract](rag/03-QCOW2-STATE-CONTRACT.md) describes these
operations. Consult the main CLI help for exact arguments; review sensitive
data before sharing a stateful snapshot.

## Reproducible qualification and limits of the evidence

Fast controls are part of tests/Run-Tests.ps1 and
python -B -m unittest discover -s tests -p test_workstation_runner.py -v.
They cover explicit policy validation, exact source inventory, replacement and
attribute controls, host byte/deadline bounds, ZIP traversal and link refusal,
FIFO nonblocking refusal, duplicate-dispatch prevention, receipt consistency
and indeterminate recovery.

The packaged Windows campaign must execute the new task workflow against a
real prepared guest, retrieve a verified artifact, exercise privilege and
offline-network negatives, enforce a task deadline against descendants, and
verify generation-fenced retirement/reset. Pure tests and mocked systemd
inspection do not constitute real guest acceptance. Packaging verification,
supported Windows lanes, standard-user ACL controls, TCG and physical WHPX
results are distinct evidence. An unavailable runner or failed READY gate is
reported as such, never as PASS.

Implementation references:
[Git archive attributes](https://git-scm.com/docs/git-archive),
[Git process and transport controls](https://git-scm.com/docs/git),
[systemd-run 255](https://www.freedesktop.org/software/systemd/man/255/systemd-run.html),
[systemd cgroup limits](https://www.freedesktop.org/software/systemd/man/255/systemd.resource-control.html),
[systemd descendant cleanup](https://www.freedesktop.org/software/systemd/man/255/systemd.kill.html).
