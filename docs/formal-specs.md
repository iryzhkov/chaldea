# Formal specifications

`specs/` holds TLA+ models of Chaldea protocols where concurrency and partial
failure make ordinary tests weak. A model describes the protocol, not the code:
who sends what, what can fail and which steps can interleave. TLC, the TLA+
model checker, then explores every reachable state of a small instance and
either proves the stated properties for that instance or prints the shortest
sequence of steps that breaks one.

Run every model with:

```sh
npm run specs:check                         # locally, needs nothing installed
chaldea exec -- sh scripts/check-specs.sh   # on a job host
```

The script uses Java 11+ from PATH when present and otherwise downloads a
pinned Temurin JRE. It always downloads a pinned `tla2tools.jar`. Both are
verified by SHA-256 and cached in `CHALDEA_SPEC_CACHE`. Set `SPEC_TRACES=1` to
print the counterexample of each model that is expected to fail. CI runs the
script as the `specs` lane.

Each model configuration has an expected result. A configuration of a known-bad
design must keep failing: if it starts passing, the model no longer captures
the bug it documents.

## exec-dispatch

`specs/exec-dispatch/ExecDispatch.tla` models `chaldea exec` dispatch:
ordered fallback across hosts, the busy-host queue with one winner, server
admission and slots, sandbox launch, signals, crashes and network drops. The
header of the module lists what it abstracts away and which assumptions it
makes. The properties are:

- **AtMostOnce**: one invocation's sandbox starts on at most one host.
- **ServerRefusalHonest**: no attempt for which a server sent `refused` ever
  starts its sandbox, before or after the frame. This is the server promise
  itself, checked even where the client would ignore the frame.
- **RefusedHonest**: a journal entry says `refused` only if that attempt never
  started.
- **FinishedHonest**: a journal entry says `finished` only after a confirmed
  exit status from a sandbox that started and exited by itself. It does not
  prove the requested executable ran: an `execvp` failure inside the sandbox
  also produces an exit status.
- **SlotConsistent**: a slot is held exactly by the session that uses it.
- **NoOrphanGuest**: a guest runs only while its session holds the slot. The
  model kills a guest tree atomically, so this does not cover the brief
  asynchronous teardown of a killed tree after the server exits.

"Starts" means bubblewrap has created the sandbox child and written its
`child-pid` launch marker; from that point the command may run.
- **EventuallyQuiet**: with fair scheduling, every invocation ends and every
  slot is freed.

| Configuration | Instance | Expected |
|---|---|---|
| `Fixed.cfg` | 2 clients, 2 hosts, 2 faults | all properties hold |
| `PreFix.cfg` | 1 client, 2 hosts, 1 fault | AtMostOnce violated |
| `UnreliableMarker.cfg` | 1 client, 2 hosts, 1 fault | AtMostOnce violated |

`PreFix.cfg` is the server before the fix. TLC finds an 11-step run in which a
signal reaches the server between `Popen` and the `try` block of `execute()`.
`JOB_STARTED` is still false, so the server reports `refused`, the client falls
through to the next host, and the first host's sandbox launches the command
before the exiting server's parent-death signal kills it: the command runs on
two hosts. A second race of the same kind was in the `finally` block, which
read the launch marker before killing the guest. Both windows are narrow (a
signal such as a job-sshd stop must arrive during sandbox start-up while the
client is still connected), but each breaks the documented promise.

A review found a third way to the same false refusal: `launched()` returned
false when the status file could not be read, so an I/O error after a
successful run became `refused`.

The fix sets `JOB_STARTED` before `Popen`, so every exception from then on is
reported as `uncertain`. The only refusal left after `Popen` needs all of:
the supervisor returned a normal (non-negative) status, both output pipes
reached EOF, and the status file was read and has no `child-pid`. That is
final because the supervisor returns only after pasta has exited, and pasta's
exit kills the sandbox's PID-namespace leader. Without a confirmed marker, a
supervisor killed by a signal or an unreadable status file leaves the outcome
`uncertain`. Killing the guest
before reading the marker would not be enough: the leader dies asynchronously
after pasta, so the marker could still change.

`UnreliableMarker.cfg` shows that the no-double-run guarantee also depends on
bubblewrap writing its `child-pid` status before the command can run.

Assumed and not modelled: only the server and its parent-death chain signal
the supervisor; the job's processes keep the inherited output pipes open
until they exit, so EOF on both means the tree has exited.

## Adding a model

Keep the instance small enough that TLC finishes in a few minutes: two or three
of each actor and a fault budget of one or two find most interleaving bugs.
State each property as an invariant over the model's variables, add a
configuration with its expected result to `scripts/check-specs.sh`, and add a
known-bad configuration whenever the model documents a fixed bug.
