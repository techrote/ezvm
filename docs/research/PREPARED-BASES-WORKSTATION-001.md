# Prepared-base reproducibility and capacity

## Reuse and rebuild guarantees

A validated finished base is bound to exact QCOW2 bytes by its SHA-256-derived
`baseId`. The builder validates a standalone image, marks the image and manifest
read-only, then publishes a completely validated candidate by same-volume rename.
Reuse of that finished base is reproducible reuse. Fresh builds are repeatable
procedures with provenance; they are not promised to be byte-identical.
See [BaseBuilder.ps1](../../src/EzVm/BaseBuilder.ps1).

The [Ubuntu manifest](../../manifests/ubuntu-noble-amd64.json) pins publication
`20260926` and an image SHA-256. The [QEMU manifest](../../manifests/qemu-windows.json)
pins QEMU `11.1.0`, provider build `20260811`, archive SHA-512 and size, and
extractor SHA-256 digests and sizes. The [recipe](../../src/EzVm/BaseRecipe.ps1)
digests the baseline and two cloud-init templates; repository text uses LF.

The [base cloud-init template](../../guest/base-cloud-init/user-data.yaml) uses
`package_update: true` and `package_upgrade: false` with package names from the
[baseline](../../guest/base-cloud-init/baseline.json). These do not pin dependency
versions or an immutable apt snapshot. Provenance records source/recipe/QEMU
digests and OS/cloud-init versions, but no complete resolved Debian package
inventory or package archive hashes. Installation times, a fresh build identity
and filesystem variance also prevent a byte-reproducibility claim.

For repeatable disposable work, retain a validated base and its manifest, select
the complete base ID, and create one-level overlays from it. Preserve the complete
stopped managed root for relocation. Never replace a base beneath active overlays.
Byte-identical fresh rebuilds would require separately reviewed immutable package
repositories, complete dependency resolution and image normalization.

## Builder capacity and uncertain termination

The default builder requests two vCPUs, 4,096 MiB and a 16 GiB virtual disk.
It now acquires the same root capacity lock as managed instance start and records
one guest plus its recipe CPU/RAM assignment before any provisioning launch.
The lock remains held for base preparation, conservatively serializing new starts.
Existing guests may keep running only when the builder fits the configured totals.
See [Capacity.ps1](../../src/EzVm/Capacity.ps1).

The durable `runtime/locks/prepared-base-capacity.json` record retains build ID,
controller PID/start time, assigned resources and observed child PID/start time.
A surviving reservation is counted and reported as unknown ownership; it never
frees capacity merely because the caller vanished. Normal completion clears it
only through its owning invocation, after either no launch was attempted or the
exact owned process was positively observed exited. Failed or unobservable child
termination retains the record, blocks later starts/builds and preserves staging
evidence. Replacement or corrupt records are not overwritten or deleted.

This conservative recovery boundary has no automatic stale-reservation cleanup.
Do not delete its journal to bypass admission. Preserve the journal and staging
evidence and reconcile actual process ownership before recovery. A failed build
never promotes an authoritative base.

## Accelerator and resource meaning

Both base and instance builders default to explicit WHPX. TCG requires explicit
selection and uses `tcg,thread=single` plus `-cpu max`; an unavailable WHPX
accelerator is not silently replaced. Guest vCPU count remains as requested, but
single-thread TCG does not run those vCPUs concurrently on separate host cores.
Hosted TCG results do not qualify physical WHPX behavior or performance.

Instance and builder RAM/vCPU allocations become explicit QEMU `-m` and `-smp`
arguments. Current integration defaults limit one root to four assigned guests,
16 vCPUs and 32,768 MiB guest RAM. Transitional managed instances and base build
reservations count. These are allocation ceilings, not measurements of free host
memory, QEMU overhead, other portable roots, host CPU utilization or disk space.
The [configuration](../../config/defaults.json) is authoritative for each candidate.

## Network and evidence boundary

Guest user networking has IPv6 disabled, loopback SSH/QMP host listeners and an
explicit loopback NoCloud forward. These builders add no host-directory share.
User networking permits outbound traffic; it is not an offline or egress-deny
policy. Base setup and task networking must retain explicit operator choices.

Base tool-presence and identity-cleanup evidence does not replace authenticated
instance READY, current-boot finalization or the functional coding checks. Native
Windows fixtures and Linux controls qualify only what they execute. Fresh
exact-candidate Windows package and full release evidence remain required.
