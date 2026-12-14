--------------------------- MODULE ExecDispatch ---------------------------
(***************************************************************************)
(* A model of `chaldea exec` dispatch: the client in src/exec/client.ts    *)
(* and src/exec/queue.ts, and the job server in host/chaldea-job-server.   *)
(*                                                                         *)
(* The client tries hosts in preference order.  A host that refuses       *)
(* before execution (busy, unreachable, storage, a refusal frame) lets the *)
(* client fall through to the next host.  When every reachable host is     *)
(* busy, the client queues on all of them at once and sends go (G) and the *)
(* job (Q) only to the first host that reports a free slot (Y).            *)
(*                                                                         *)
(* The whole fallback design rests on one server promise, stated in        *)
(* docs/exec-v0.md: the server never sends `refused` once a job's command  *)
(* has launched.  The server decides that from a launch marker that        *)
(* bubblewrap writes (`child-pid` on --json-status-fd), read by            *)
(* `launched()` into the JOB_STARTED flag.  This model checks that         *)
(* promise and the properties that depend on it:                           *)
(*                                                                         *)
(*   AtMostOnce      one invocation's sandbox starts on at most one host   *)
(*   ServerRefusalHonest  no attempt a server refused ever starts          *)
(*   RefusedHonest   a journal entry says `refused` only if that attempt   *)
(*                   never started                                         *)
(*   FinishedHonest  `finished` only after a confirmed exit status from a  *)
(*                   sandbox that started and exited by itself             *)
(*                                                                         *)
(* "Starts" means bubblewrap created the sandbox child and wrote its       *)
(* `child-pid` marker; from then on the command may run.                   *)
(*   SlotConsistent  a host slot is held exactly by the session using it  *)
(*   NoOrphanGuest   a guest process lives only while its session holds a *)
(*                   slot                                                  *)
(*                                                                         *)
(* What is abstracted away: snapshot upload, artifacts, the journal's file *)
(* format, recovery/fetch, multiple slots per host and SSH multiplexing.   *)
(* Each host has one slot.  Faults (unreachable hosts, network drops,      *)
(* server crashes, signals, sandbox setup failure, preemption and          *)
(* refusals after the request) share one budget, MaxFaults, which keeps    *)
(* the state space finite.                                                 *)
(*                                                                         *)
(* ConservativeStart selects the server's exception path.  FALSE models    *)
(* the code before the fix: JOB_STARTED is read from the marker before the *)
(* guest is killed, so the guest can launch after a negative read, and a   *)
(* signal arriving between Popen and the try block skips the read          *)
(* entirely.  TRUE models the fix: JOB_STARTED is set before Popen, so any *)
(* exception after that point reports `uncertain`.  The only refusal left  *)
(* after Popen is a sandbox that exited by itself without the marker.      *)
(* That read is final: the supervisor exits only after pasta, and pasta's  *)
(* exit kills the sandbox's PID-namespace leader, so nothing can launch    *)
(* later.  (Kill-then-read would not be enough: the leader dies            *)
(* asynchronously after pasta, so the marker can change after the kill.)   *)
(*                                                                         *)
(* Assumed and not modelled: only the server and its parent-death chain    *)
(* signal the supervisor, and a killed guest tree is gone before the slot  *)
(* lock is released.                                                       *)
(*                                                                         *)
(* MarkerReliable states the assumption about bubblewrap: TRUE means the   *)
(* marker is always written before the command can run.  FALSE lets a      *)
(* launch happen without the marker, which shows what breaks if it fails. *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Clients,         \* concurrent `chaldea exec` invocations
    Order,           \* host preference order, a sequence of distinct hosts
    NoClient,        \* model value: a free slot
    NoHost,          \* model value: no current host
    MaxFaults,       \* bound on injected faults across the whole behaviour
    ConservativeStart, \* BOOLEAN, see the header
    MarkerReliable   \* BOOLEAN, see the header

Hosts == {Order[i] : i \in 1..Len(Order)}
N == Len(Order)
\* Direct attempts are numbered by host position; the queue winner is N + 1.
QueueAttempt == N + 1
Attempts == 1..QueueAttempt

Outcomes == {"none", "refused", "uncertain", "finished", "preempted"}
Messages == {"H", "Y", "O", "X", "Rbusy", "Rrefused", "Runcertain",
             "Rpreempted", "EOF"}

\* Server session states.  "hello": direct admission holds a slot and sent H.
\* "qwait": queue connection waiting for a slot.  "qready": slot held, Y sent,
\* waiting for G.  "req": job request received, before Popen.  "spawned":
\* Popen returned, before execute()'s try block.  "running": inside the try.
\* "fin1"/"fin2": the two steps of execute()'s finally block on an exception.  "dying": a refusal was sent from
\* outside the try block and the server is exiting.
Inactive == {"none", "gone", "done"}
Holding == {"hello", "qready", "req", "spawned", "running", "fin1", "fin2", "dying"}
Active == Holding \cup {"qwait"}
GuestStates == {"spawned", "running", "fin1", "fin2", "dying"}

VARIABLES
    cpc,           \* client phase: "next", "hello", "sent", "queue", "done"
    cidx,          \* next host position for a direct attempt
    chost,         \* host of the current attempt
    catt,          \* current attempt number
    started,       \* client saw an O/S/A/B/X frame in the current attempt
    busy,          \* hosts that answered busy during the direct pass
    qlive,         \* hosts with a live queue connection
    journal,       \* [Clients -> [Attempts -> Outcomes]]
    chan,          \* server-to-client frames, [Clients -> [Hosts -> Seq]]
    netcut,        \* the connection was cut; later server frames are lost
    ss,            \* server session state per client and host
    satt,          \* attempt a session serves
    holder,        \* slot holder per host
    alive,         \* the guest process tree exists
    sl,            \* the guest command actually began (ground truth)
    marker,        \* bubblewrap's launch marker was written
    js,            \* the server's JOB_STARTED flag for this session
    outSent,       \* the server streamed output for this session
    launchedAtts,  \* attempts whose command began, per client (ground truth)
    completedAtts, \* attempts whose sandbox child exited by itself
    refusedAtts,   \* attempts whose admitted session sent a `refused` frame
                   \* (a refusal before the greeting has no session and
                   \* cannot start a sandbox, so it is not recorded)
    faults

clientVars == <<cpc, cidx, chost, catt, started, busy, qlive, journal>>
guestVars == <<alive, sl, marker, js, outSent>>
vars == <<cpc, cidx, chost, catt, started, busy, qlive, journal, chan, netcut,
          ss, satt, holder, alive, sl, marker, js, outSent, launchedAtts,
          completedAtts, refusedAtts, faults>>

TypeOK ==
    /\ cpc \in [Clients -> {"next", "hello", "sent", "queue", "done"}]
    /\ cidx \in [Clients -> 1..(N + 1)]
    /\ chost \in [Clients -> Hosts \cup {NoHost}]
    /\ catt \in [Clients -> Attempts]
    /\ started \in [Clients -> BOOLEAN]
    /\ busy \in [Clients -> SUBSET Hosts]
    /\ qlive \in [Clients -> SUBSET Hosts]
    /\ journal \in [Clients -> [Attempts -> Outcomes]]
    /\ \A c \in Clients, h \in Hosts : \A i \in 1..Len(chan[c][h]) : chan[c][h][i] \in Messages
    /\ netcut \in [Clients -> [Hosts -> BOOLEAN]]
    /\ ss \in [Clients -> [Hosts -> Inactive \cup Active]]
    /\ satt \in [Clients -> [Hosts -> Attempts]]
    /\ holder \in [Hosts -> Clients \cup {NoClient}]
    /\ alive \in [Clients -> [Hosts -> BOOLEAN]]
    /\ sl \in [Clients -> [Hosts -> BOOLEAN]]
    /\ marker \in [Clients -> [Hosts -> BOOLEAN]]
    /\ js \in [Clients -> [Hosts -> BOOLEAN]]
    /\ outSent \in [Clients -> [Hosts -> BOOLEAN]]
    /\ launchedAtts \in [Clients -> SUBSET Attempts]
    /\ completedAtts \in [Clients -> SUBSET Attempts]
    /\ refusedAtts \in [Clients -> SUBSET Attempts]
    /\ faults \in 0..MaxFaults

Init ==
    /\ cpc = [c \in Clients |-> "next"]
    /\ cidx = [c \in Clients |-> 1]
    /\ chost = [c \in Clients |-> NoHost]
    /\ catt = [c \in Clients |-> 1]
    /\ started = [c \in Clients |-> FALSE]
    /\ busy = [c \in Clients |-> {}]
    /\ qlive = [c \in Clients |-> {}]
    /\ journal = [c \in Clients |-> [a \in Attempts |-> "none"]]
    /\ chan = [c \in Clients |-> [h \in Hosts |-> <<>>]]
    /\ netcut = [c \in Clients |-> [h \in Hosts |-> FALSE]]
    /\ ss = [c \in Clients |-> [h \in Hosts |-> "none"]]
    /\ satt = [c \in Clients |-> [h \in Hosts |-> 1]]
    /\ holder = [h \in Hosts |-> NoClient]
    /\ alive = [c \in Clients |-> [h \in Hosts |-> FALSE]]
    /\ sl = [c \in Clients |-> [h \in Hosts |-> FALSE]]
    /\ marker = [c \in Clients |-> [h \in Hosts |-> FALSE]]
    /\ js = [c \in Clients |-> [h \in Hosts |-> FALSE]]
    /\ outSent = [c \in Clients |-> [h \in Hosts |-> FALSE]]
    /\ launchedAtts = [c \in Clients |-> {}]
    /\ completedAtts = [c \in Clients |-> {}]
    /\ refusedAtts = [c \in Clients |-> {}]
    /\ faults = 0

\* A frame the server writes is lost once the connection has been cut.
Send(c, h, m) ==
    chan' = [chan EXCEPT ![c][h] = IF netcut[c][h] THEN @ ELSE Append(@, m)]

\* Record that the server for this session emitted `refused`, whether or not
\* the frame reaches the client.
NoteRefusal(c, h, m) ==
    refusedAtts' = IF m = "Rrefused"
                   THEN [refusedAtts EXCEPT ![c] = @ \cup {satt[c][h]}]
                   ELSE refusedAtts

Release(h) == holder' = [holder EXCEPT ![h] = NoClient]
SetSS(c, h, s) == ss' = [ss EXCEPT ![c][h] = s]
Record(c, o) == journal' = [journal EXCEPT ![c][catt[c]] = o]
Pop(c, h) == chan' = [chan EXCEPT ![c][h] = Tail(@)]
Fault == faults < MaxFaults /\ faults' = faults + 1

\* Move to the next host in preference order (fallback).
Advance(c) ==
    /\ cidx' = [cidx EXCEPT ![c] = @ + 1]
    /\ cpc' = [cpc EXCEPT ![c] = "next"]
    /\ started' = [started EXCEPT ![c] = FALSE]

Finish(c) ==
    /\ cpc' = [cpc EXCEPT ![c] = "done"]
    /\ UNCHANGED <<cidx, started>>

Refusal(flag) == IF flag THEN "Runcertain" ELSE "Rrefused"

(***************************************************************************)
(* Client                                                                  *)
(***************************************************************************)

\* runOnHost connects to the next host.  The server's admission_lock either
\* takes the free slot and sends H, or answers busy.  A fault makes the host
\* unreachable, or refuses it before H (storage unavailable).
ConnectDirect(c) ==
    /\ cpc[c] = "next"
    /\ cidx[c] <= N
    /\ LET h == Order[cidx[c]] IN
        /\ ss[c][h] \in Inactive
        /\ chost' = [chost EXCEPT ![c] = h]
        /\ catt' = [catt EXCEPT ![c] = cidx[c]]
        /\ cpc' = [cpc EXCEPT ![c] = "hello"]
        /\ netcut' = [netcut EXCEPT ![c][h] = FALSE]
        /\ \/ /\ holder[h] = NoClient
              /\ holder' = [holder EXCEPT ![h] = c]
              /\ SetSS(c, h, "hello")
              /\ satt' = [satt EXCEPT ![c][h] = cidx[c]]
              /\ chan' = [chan EXCEPT ![c][h] = <<"H">>]
              /\ UNCHANGED faults
           \/ /\ holder[h] # NoClient
              /\ chan' = [chan EXCEPT ![c][h] = <<"Rbusy">>]
              /\ UNCHANGED <<holder, ss, satt, faults>>
           \/ /\ Fault
              /\ \E m \in {"EOF", "Rrefused"} : chan' = [chan EXCEPT ![c][h] = <<m>>]
              /\ UNCHANGED <<holder, ss, satt>>
    /\ UNCHANGED <<cidx, started, busy, qlive, journal, guestVars, launchedAtts, completedAtts, refusedAtts>>

\* The greeting.  H starts the upload: requestSent becomes true and the
\* server moves to "req" when the connection is intact.  A refusal or a
\* close before the request is definite non-execution: fall through.
ClientHello(c) ==
    /\ cpc[c] = "hello"
    /\ chan[c][chost[c]] # <<>>
    /\ LET h == chost[c]
           m == Head(chan[c][h]) IN
        /\ Pop(c, h)
        /\ \/ /\ m = "H"
              /\ cpc' = [cpc EXCEPT ![c] = "sent"]
              /\ ss' = IF netcut[c][h] THEN ss ELSE [ss EXCEPT ![c][h] = "req"]
              /\ UNCHANGED <<cidx, started, busy, journal>>
           \/ /\ m \in {"Rbusy", "Rrefused", "EOF"}
              /\ Record(c, "refused")
              /\ busy' = IF m = "Rbusy" THEN [busy EXCEPT ![c] = @ \cup {h}] ELSE busy
              /\ Advance(c)
              /\ UNCHANGED ss
    /\ UNCHANGED <<chost, catt, qlive, netcut, satt, holder, guestVars,
                   launchedAtts, completedAtts, refusedAtts, faults>>

\* After the request: fallbackAllowed() permits another host only for a
\* `refused` frame before any output, and only on the automatic direct path.
\* The queue winner runs with automatic = false and never falls through.
ClientSent(c) ==
    /\ cpc[c] = "sent"
    /\ chan[c][chost[c]] # <<>>
    /\ LET h == chost[c]
           m == Head(chan[c][h])
           auto == catt[c] <= N IN
        /\ Pop(c, h)
        /\ \/ /\ m = "O"
              /\ started' = [started EXCEPT ![c] = TRUE]
              /\ UNCHANGED <<cpc, cidx, journal>>
           \/ m = "X" /\ Record(c, "finished") /\ Finish(c)
           \/ m = "Rrefused" /\ auto /\ ~started[c] /\ Record(c, "refused") /\ Advance(c)
           \/ m = "Rrefused" /\ auto /\ started[c] /\ Record(c, "uncertain") /\ Finish(c)
           \/ m = "Rrefused" /\ ~auto /\ Record(c, "refused") /\ Finish(c)
           \/ m = "Runcertain" /\ Record(c, "uncertain") /\ Finish(c)
           \/ m = "Rpreempted" /\ Record(c, "preempted") /\ Finish(c)
           \/ m = "EOF" /\ Record(c, "uncertain") /\ Finish(c)
    /\ UNCHANGED <<chost, catt, busy, qlive, netcut, ss, satt, holder, guestVars,
                   launchedAtts, completedAtts, refusedAtts, faults>>

\* The direct pass is over.  With busy hosts, open one queue connection to
\* each of them; otherwise the invocation ends (exit 69).
StartQueue(c) ==
    /\ cpc[c] = "next"
    /\ cidx[c] = N + 1
    /\ IF busy[c] = {}
       THEN /\ cpc' = [cpc EXCEPT ![c] = "done"]
            /\ UNCHANGED <<catt, qlive, chan, netcut, ss, satt>>
       ELSE /\ \A h \in busy[c] : ss[c][h] \in Inactive
            /\ cpc' = [cpc EXCEPT ![c] = "queue"]
            /\ catt' = [catt EXCEPT ![c] = QueueAttempt]
            /\ qlive' = [qlive EXCEPT ![c] = busy[c]]
            /\ ss' = [ss EXCEPT ![c] = [h \in Hosts |-> IF h \in busy[c] THEN "qwait" ELSE @[h]]]
            /\ chan' = [chan EXCEPT ![c] = [h \in Hosts |-> IF h \in busy[c] THEN <<>> ELSE @[h]]]
            /\ netcut' = [netcut EXCEPT ![c] = [h \in Hosts |-> IF h \in busy[c] THEN FALSE ELSE @[h]]]
            /\ satt' = [satt EXCEPT ![c] = [h \in Hosts |-> IF h \in busy[c] THEN QueueAttempt ELSE @[h]]]
    /\ UNCHANGED <<cidx, chost, started, busy, journal, holder, guestVars,
                   launchedAtts, completedAtts, refusedAtts, faults>>

\* Cancelling a queue connection (C frame or EOF) makes its server release
\* any slot it took and exit before go.
Cancelled(c, others) ==
    /\ ss' = [ss EXCEPT ![c] = [h \in Hosts |->
                IF h \in others /\ @[h] \in {"qwait", "qready"} THEN "gone" ELSE @[h]]]
    /\ holder' = [h \in Hosts |->
                IF h \in others /\ holder[h] = c /\ ss[c][h] = "qready" THEN NoClient ELSE holder[h]]

\* The first Y wins: send G and Q to it and cancel every other queue
\* connection.  A queue connection that closes or refuses is skipped.
ClientQueueRecv(c, h) ==
    /\ cpc[c] = "queue"
    /\ h \in qlive[c]
    /\ chan[c][h] # <<>>
    /\ LET m == Head(chan[c][h])
           others == qlive[c] \ {h} IN
        IF m = "Y"
        THEN /\ cpc' = [cpc EXCEPT ![c] = "sent"]
             /\ chost' = [chost EXCEPT ![c] = h]
             /\ started' = [started EXCEPT ![c] = FALSE]
             /\ qlive' = [qlive EXCEPT ![c] = {}]
             \* Cancelled leaves h alone; ServerGo later moves it to "req".
             /\ Cancelled(c, others)
             /\ chan' = [chan EXCEPT ![c] = [x \in Hosts |->
                    IF x = h THEN Tail(@[x]) ELSE IF x \in others THEN <<>> ELSE @[x]]]
             /\ UNCHANGED <<cidx, journal>>
        ELSE /\ qlive' = [qlive EXCEPT ![c] = others]
             /\ Pop(c, h)
             /\ cpc' = IF others = {} THEN [cpc EXCEPT ![c] = "done"] ELSE cpc
             /\ UNCHANGED <<chost, started, ss, holder, cidx, journal>>
    /\ UNCHANGED <<catt, busy, netcut, satt, guestVars, launchedAtts, completedAtts, refusedAtts, faults>>

\* The winner's session moves to "req" when G and Q arrive.  Kept as its
\* own step so other events can interleave between choosing and sending.
ServerGo(c, h) ==
    /\ cpc[c] = "sent"
    /\ chost[c] = h
    /\ catt[c] = QueueAttempt
    /\ ss[c][h] = "qready"
    /\ ~netcut[c][h]
    /\ SetSS(c, h, "req")
    /\ UNCHANGED <<clientVars, chan, netcut, satt, holder, guestVars,
                   launchedAtts, completedAtts, refusedAtts, faults>>

QueueTimeout(c) ==
    /\ cpc[c] = "queue"
    /\ cpc' = [cpc EXCEPT ![c] = "done"]
    /\ qlive' = [qlive EXCEPT ![c] = {}]
    /\ Cancelled(c, qlive[c])
    /\ UNCHANGED <<cidx, chost, catt, started, busy, journal, chan, netcut, satt,
                   guestVars, launchedAtts, completedAtts, refusedAtts, faults>>

(***************************************************************************)
(* Server                                                                  *)
(***************************************************************************)

QueueAcquire(c, h) ==
    /\ ss[c][h] = "qwait"
    /\ holder[h] = NoClient
    /\ ~netcut[c][h]
    /\ holder' = [holder EXCEPT ![h] = c]
    /\ SetSS(c, h, "qready")
    /\ Send(c, h, "Y")
    /\ UNCHANGED <<clientVars, netcut, satt, guestVars, launchedAtts, completedAtts, refusedAtts, faults>>

\* EOF on the server's stdin before Popen: exit, releasing the slot.
ServerEOF(c, h) ==
    /\ netcut[c][h]
    /\ ss[c][h] \in {"hello", "qwait", "qready", "req"}
    /\ SetSS(c, h, "gone")
    /\ holder' = IF ss[c][h] = "qwait" THEN holder ELSE [holder EXCEPT ![h] = NoClient]
    /\ UNCHANGED <<clientVars, chan, netcut, satt, guestVars, launchedAtts, completedAtts, refusedAtts, faults>>

\* validate(), idle_policy() or admission() refuses before Popen.
RefuseRequest(c, h) ==
    /\ ss[c][h] = "req"
    /\ Fault
    /\ Send(c, h, "Rrefused")
    /\ NoteRefusal(c, h, "Rrefused")
    /\ SetSS(c, h, "gone")
    /\ Release(h)
    /\ UNCHANGED <<clientVars, netcut, satt, guestVars, launchedAtts, completedAtts>>

Spawn(c, h) ==
    /\ ss[c][h] = "req"
    /\ SetSS(c, h, "spawned")
    /\ alive' = [alive EXCEPT ![c][h] = TRUE]
    /\ sl' = [sl EXCEPT ![c][h] = FALSE]
    /\ marker' = [marker EXCEPT ![c][h] = FALSE]
    /\ js' = [js EXCEPT ![c][h] = ConservativeStart]
    /\ outSent' = [outSent EXCEPT ![c][h] = FALSE]
    /\ UNCHANGED <<clientVars, chan, netcut, satt, holder, launchedAtts, completedAtts, refusedAtts, faults>>

EnterTry(c, h) ==
    /\ ss[c][h] = "spawned"
    /\ SetSS(c, h, "running")
    /\ UNCHANGED <<clientVars, chan, netcut, satt, holder, guestVars, launchedAtts, completedAtts, refusedAtts, faults>>

\* The sandboxed command begins.  The guest process tree runs independently
\* of the server's control flow, so this can interleave with any server step
\* while the tree is alive.
GuestLaunch(c, h) ==
    /\ alive[c][h]
    /\ ~sl[c][h]
    /\ sl' = [sl EXCEPT ![c][h] = TRUE]
    /\ launchedAtts' = [launchedAtts EXCEPT ![c] = @ \cup {satt[c][h]}]
    /\ \E w \in (IF MarkerReliable THEN {TRUE} ELSE BOOLEAN) :
            marker' = [marker EXCEPT ![c][h] = w]
    /\ UNCHANGED <<clientVars, chan, netcut, ss, satt, holder, alive, js, outSent,
                   completedAtts, refusedAtts, faults>>

\* Sandbox or network setup fails before the command begins.
SetupFailure(c, h) ==
    /\ alive[c][h]
    /\ ~sl[c][h]
    /\ Fault
    /\ alive' = [alive EXCEPT ![c][h] = FALSE]
    /\ UNCHANGED <<clientVars, chan, netcut, ss, satt, holder, sl, marker, js, outSent,
                   launchedAtts, completedAtts, refusedAtts>>

GuestOutput(c, h) ==
    /\ ss[c][h] = "running"
    /\ alive[c][h] /\ sl[c][h] /\ ~outSent[c][h]
    /\ Send(c, h, "O")
    /\ outSent' = [outSent EXCEPT ![c][h] = TRUE]
    /\ UNCHANGED <<clientVars, netcut, ss, satt, holder, alive, sl, marker, js,
                   launchedAtts, completedAtts, refusedAtts, faults>>

GuestFinish(c, h) ==
    /\ alive[c][h] /\ sl[c][h]
    /\ alive' = [alive EXCEPT ![c][h] = FALSE]
    /\ completedAtts' = [completedAtts EXCEPT ![c] = @ \cup {satt[c][h]}]
    /\ UNCHANGED <<clientVars, chan, netcut, ss, satt, holder, sl, marker, js, outSent,
                   launchedAtts, refusedAtts, faults>>

\* process.wait() returned with a normal status and both output pipes
\* reached EOF: the tree exited by itself.  (A supervisor killed by a signal
\* without a confirmed marker is handled like Interrupt: the fixed server
\* treats a negative status as an exception unless the marker is present,
\* in which case it reports the signal-derived exit status.)  With the marker, send the exit status (X).  Without it,
\* the sandbox failed before the command: JOB_STARTED becomes false and R
\* says refused.  Reading the status file can fail (a fault); before the fix
\* launched() turned that into "no marker" and so into a refusal, after the
\* fix an unreadable marker leaves the outcome uncertain.
ObserveExit(c, h) ==
    /\ ss[c][h] = "running"
    /\ ~alive[c][h]
    /\ \/ /\ marker[c][h]
          /\ Send(c, h, "X") /\ NoteRefusal(c, h, "X")
          /\ SetSS(c, h, "done") /\ UNCHANGED <<js, faults>>
       \/ /\ ~marker[c][h]
          /\ Send(c, h, "Rrefused") /\ NoteRefusal(c, h, "Rrefused")
          /\ SetSS(c, h, "gone")
          /\ js' = [js EXCEPT ![c][h] = FALSE]
          /\ UNCHANGED faults
       \/ /\ marker[c][h]
          /\ Fault
          /\ LET m == IF ConservativeStart THEN "Runcertain" ELSE "Rrefused" IN
                Send(c, h, m) /\ NoteRefusal(c, h, m)
          /\ SetSS(c, h, "gone")
          /\ js' = [js EXCEPT ![c][h] = ConservativeStart]
    /\ Release(h)
    /\ UNCHANGED <<clientVars, netcut, satt, alive, sl, marker, outSent,
                   launchedAtts, completedAtts>>

Preempt(c, h) ==
    /\ ss[c][h] = "running"
    /\ alive[c][h] /\ sl[c][h]
    /\ Fault
    /\ alive' = [alive EXCEPT ![c][h] = FALSE]
    /\ Send(c, h, "Rpreempted")
    /\ SetSS(c, h, "gone")
    /\ Release(h)
    /\ UNCHANGED <<clientVars, netcut, satt, sl, marker, js, outSent,
                   launchedAtts, completedAtts, refusedAtts>>

\* A signal (SIGTERM/SIGHUP/SIGINT/SIGALRM) or another exception reaches
\* the server while the guest tree exists.  EOF on stdin after a network
\* cut raises ConnectionError the same way and costs no extra fault.
\* Before the fix, an exception between Popen and the try block bypasses
\* execute()'s finally: JOB_STARTED stays false, R says refused, and the
\* guest dies only when the exiting server's parent-death signal fires.
Interrupt(c, h) ==
    /\ ss[c][h] \in {"spawned", "running"}
    /\ IF netcut[c][h] THEN UNCHANGED faults ELSE Fault
    /\ IF ss[c][h] = "spawned" /\ ~ConservativeStart
       THEN /\ Send(c, h, Refusal(js[c][h]))
            /\ NoteRefusal(c, h, Refusal(js[c][h]))
            /\ SetSS(c, h, "dying")
       ELSE /\ SetSS(c, h, "fin1")
            /\ UNCHANGED <<chan, refusedAtts>>
    /\ UNCHANGED <<clientVars, netcut, satt, holder, guestVars, launchedAtts, completedAtts>>

\* execute()'s finally block.  Before the fix: JOB_STARTED |= launched(),
\* then kill.  After the fix JOB_STARTED is already true: kill.
FinallyFirst(c, h) ==
    /\ ss[c][h] = "fin1"
    /\ SetSS(c, h, "fin2")
    /\ IF ConservativeStart
       THEN alive' = [alive EXCEPT ![c][h] = FALSE] /\ UNCHANGED js
       ELSE js' = [js EXCEPT ![c][h] = @ \/ marker[c][h]] /\ UNCHANGED alive
    /\ UNCHANGED <<clientVars, chan, netcut, satt, holder, sl, marker, outSent,
                   launchedAtts, completedAtts, refusedAtts, faults>>

\* The second finally step, then the top-level handler sends R from
\* JOB_STARTED and the server exits, releasing its slot lock.
FinallySecond(c, h) ==
    /\ ss[c][h] = "fin2"
    /\ Send(c, h, Refusal(js[c][h]))
    /\ NoteRefusal(c, h, Refusal(js[c][h]))
    /\ alive' = [alive EXCEPT ![c][h] = FALSE]
    /\ SetSS(c, h, "gone")
    /\ Release(h)
    /\ UNCHANGED <<clientVars, netcut, satt, sl, marker, js, outSent,
                   launchedAtts, completedAtts, faults>>

\* The server process exits after an R sent outside execute(); parent-death
\* signals then kill the guest tree.
ServerExit(c, h) ==
    /\ ss[c][h] = "dying"
    /\ alive' = [alive EXCEPT ![c][h] = FALSE]
    /\ SetSS(c, h, "gone")
    /\ Release(h)
    /\ UNCHANGED <<clientVars, chan, netcut, satt, sl, marker, js, outSent,
                   launchedAtts, completedAtts, refusedAtts, faults>>

\* SIGKILL, OOM or a host crash: no R frame, the connection closes.
Crash(c, h) ==
    /\ ss[c][h] \in Active
    /\ Fault
    /\ Send(c, h, "EOF")
    /\ netcut' = [netcut EXCEPT ![c][h] = TRUE]
    /\ alive' = [alive EXCEPT ![c][h] = FALSE]
    /\ SetSS(c, h, "gone")
    /\ holder' = IF ss[c][h] = "qwait" THEN holder ELSE [holder EXCEPT ![h] = NoClient]
    /\ UNCHANGED <<clientVars, satt, sl, marker, js, outSent, launchedAtts, completedAtts, refusedAtts>>

\* The network drops: frames in flight may be lost, the client then sees
\* EOF, and the server later sees EOF on its stdin.
NetDrop(c, h) ==
    /\ ss[c][h] \in Active
    /\ ~netcut[c][h]
    /\ Fault
    /\ \E k \in 0..Len(chan[c][h]) :
            chan' = [chan EXCEPT ![c][h] = SubSeq(@, 1, k) \o <<"EOF">>]
    /\ netcut' = [netcut EXCEPT ![c][h] = TRUE]
    /\ UNCHANGED <<clientVars, ss, satt, holder, guestVars, launchedAtts, completedAtts, refusedAtts>>

Terminated ==
    /\ \A c \in Clients : cpc[c] = "done"
    /\ \A c \in Clients, h \in Hosts : ss[c][h] \in Inactive /\ ~alive[c][h]
    /\ UNCHANGED vars

Next ==
    \/ \E c \in Clients :
        \/ ConnectDirect(c) \/ ClientHello(c) \/ ClientSent(c)
        \/ StartQueue(c) \/ QueueTimeout(c)
        \/ \E h \in Hosts :
            \/ ClientQueueRecv(c, h) \/ ServerGo(c, h) \/ QueueAcquire(c, h)
            \/ ServerEOF(c, h) \/ RefuseRequest(c, h) \/ Spawn(c, h)
            \/ EnterTry(c, h) \/ GuestLaunch(c, h) \/ SetupFailure(c, h)
            \/ GuestOutput(c, h) \/ GuestFinish(c, h) \/ ObserveExit(c, h)
            \/ Preempt(c, h) \/ Interrupt(c, h) \/ FinallyFirst(c, h)
            \/ FinallySecond(c, h) \/ ServerExit(c, h) \/ Crash(c, h)
            \/ NetDrop(c, h)
    \/ Terminated

\* Weak fairness on the steps that always happen eventually: the client
\* reads what arrives, the server makes progress, guests finish, queues
\* time out.  Faults get no fairness, so they may never happen.
Fairness ==
    /\ \A c \in Clients :
        /\ WF_vars(ConnectDirect(c)) /\ WF_vars(ClientHello(c)) /\ WF_vars(ClientSent(c))
        /\ WF_vars(StartQueue(c)) /\ WF_vars(QueueTimeout(c))
        /\ \A h \in Hosts :
            /\ WF_vars(ClientQueueRecv(c, h)) /\ WF_vars(ServerGo(c, h))
            /\ WF_vars(ServerEOF(c, h)) /\ WF_vars(Spawn(c, h)) /\ WF_vars(EnterTry(c, h))
            /\ WF_vars(GuestLaunch(c, h)) /\ WF_vars(GuestFinish(c, h))
            /\ WF_vars(ObserveExit(c, h)) /\ WF_vars(FinallyFirst(c, h))
            /\ WF_vars(FinallySecond(c, h)) /\ WF_vars(ServerExit(c, h))

Spec == Init /\ [][Next]_vars
FairSpec == Spec /\ Fairness

(***************************************************************************)
(* Properties                                                              *)
(***************************************************************************)

AtMostOnce == \A c \in Clients : Cardinality(launchedAtts[c]) <= 1

\* The server promise from docs/exec-v0.md, checked at the server: no attempt
\* for which a server emitted `refused` ever launches, before or after the
\* frame.  This holds even where the client would not act on the frame.
ServerRefusalHonest ==
    \A c \in Clients : refusedAtts[c] \cap launchedAtts[c] = {}

\* The same promise as the client records it.
RefusedHonest ==
    \A c \in Clients, a \in Attempts :
        journal[c][a] = "refused" => a \notin launchedAtts[c]

\* `finished` means a confirmed exit status: the sandbox child started and
\* exited by itself.  It does not prove the requested executable ran (an
\* execvp failure inside the sandbox also yields an exit status).
FinishedHonest ==
    \A c \in Clients, a \in Attempts :
        journal[c][a] = "finished" => a \in completedAtts[c]

SlotConsistent ==
    /\ \A h \in Hosts : holder[h] # NoClient => ss[holder[h]][h] \in Holding
    /\ \A c \in Clients, h \in Hosts : ss[c][h] \in Holding => holder[h] = c

NoOrphanGuest ==
    \A c \in Clients, h \in Hosts : alive[c][h] => ss[c][h] \in GuestStates

\* Every invocation ends and every slot is free again.
EventuallyQuiet ==
    <>[](/\ \A c \in Clients : cpc[c] = "done"
         /\ \A h \in Hosts : holder[h] = NoClient)
=============================================================================
