# Workstation readiness investigation

## Source and observed failure

This investigation starts from PR #61 commit
`14095cb8529237416a7f2c253c301ae45cf69c6b`, based on main
`aa98d6cbe6df6b7ca27fa4050620ba776e37038d`. It retains that candidate's
single-thread TCG selection, real offline ensurepip install, prefix and installed
pip checks, and full-context timing instrumentation.

The [original main-based full run](https://github.com/techrote/ezvm/actions/runs/39952380017)
has completed with failure. Its public
[job log](https://github.com/techrote/ezvm/actions/runs/39952380017/job/120409742396)
records first-guest **provision** layout at guest uptime 217.97 to 219.86 seconds,
then bootstrap start at 219.86. The shared 90-second venv bound expires at about
308.12 seconds, status 124, while still in the create/bootstrap stage. The
host correctly refuses the failed current-boot finalizer. This evidence does
not establish that the installed pip version check was reached in that run.

The separate [six-CPU full-context run](https://github.com/techrote/ezvm/actions/runs/39950497591)
also completed with failure. Its raw guest diagnostics are encrypted to the
owner's key; the public job log establishes the failed original scenario but
does not establish the inner failure stage. No result is transferred between
the main-based and experimental candidates.

The earlier fresh direct-guest experiments described in
[Runloc #23](https://github.com/techrote/runloc/issues/23#issuecomment-6364451368)
completed the current validation in roughly 49 seconds. Those measurements
exclude the full host readiness polling/finalizer context and do not resolve
the observed full-run failure.

## Corrected mechanism

The host previously repeated a complete SSH handshake and Python guest-identity
gate only 100 milliseconds after each pending result. The guest finalizer was
simultaneously executing ensurepip. With single-thread TCG, both consume the
same emulation execution capacity. Pacing now gives a pending probe twice its
observed duration as quiet time, bounded to 250 milliseconds through five
seconds. NoCloud requests continue to be serviced every 100 milliseconds or
sooner, and all work consumes the original parent deadline.

This removes a specific source of avoidable competing work. It is a causal
correction to the polling schedule, **not yet proof that polling was the sole
cause of the hosted bootstrap timeout**. A complete fresh Windows run must
measure that claim on the changed source. Guest CPU count, memory, accelerator
selection, authentication, identity checks and functional readiness assertions
are unchanged. Background guest services are not disabled on an unproved
contention hypothesis.

The venv timeout also lacked a KILL backstop. A descendant that ignored TERM
could outlive the nominal 90-second bound. The same 90-second deadline now
escalates after five seconds; the timeout remains failure. The outer 110-second
validator bound and total host deadline remain unchanged.

## Reproduction and evidence limits

Run the complete first-party PowerShell suite with `tests/Run-Tests.ps1` on
Windows PowerShell 5.1 and the repository-pinned PowerShell 7 runtime. The new
`ReadinessPacing.Tests.ps1` executes the actual host wait loop with a slow
pending attempt, a real loopback NoCloud request, final authenticated proof and
a parent-deadline refusal. It verifies both seed responsiveness and unchanged
trust publication behavior. `Test-VenvDiagnostics.sh` also executes a real
TERM-resistant shell against the bounded TERM/KILL policy with short test
durations. Existing real offline ensurepip controls remain required.

These are control-plane and process tests. They do not qualify QEMU/WHPX,
Windows boot performance, or the complete portable release scenario. The
original complete hosted release workflow must run on this candidate, with
the original resource profiles and deadlines, before hosted readiness recovery
can be reported. Physical WHPX still requires its own actual evidence.

## Recorded environment start guard

A workstation task can supply `ExpectedIdentityGeneration` to
`Start-EzVmReadyInstance`. A missing, stale or legacy generation is refused
before tooling, controller-key creation or NoCloud setup. The unchanged
`ExpectedIntent` comparison under the runtime lifecycle lock then checks the
entire captured intent again before QEMU launch, closing the later reset race.
The optional guard does not change direct callers that omit it.
