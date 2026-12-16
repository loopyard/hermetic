-------------------------------- MODULE Peer --------------------------------
(***************************************************************************)
(* The call lifecycle of Hermetic.Peer (lib/hermetic/peer.ex) across     *)
(* reconnects.                                                             *)
(*                                                                         *)
(* One client peer (process 0, lives across connections) and one server   *)
(* peer per connection (process e for epoch e, started by the listener    *)
(* for that connection and ended with it). Either side may ask: with      *)
(* AskerIsClient the client's callers call the client peer and the server *)
(* peers run handlers; without it the server peers' callers call a server *)
(* peer and the client peer runs handlers. The second direction is where  *)
(* refs restart from 0 on each connection (a new server peer has          *)
(* next_ref: 0), so it is where a handler outliving its connection could  *)
(* answer the wrong call.                                                  *)
(*                                                                         *)
(* ForgetOnDown = TRUE is the code as it is (down/2 kills the handlers,   *)
(* stop_handlers/1, and forgets running). FALSE is the historical bug.    *)
(*                                                                         *)
(* Each peer process's calls waiting for an answer (nextRef, pending) are *)
(* touched only through the Calls* operators below, one per function of   *)
(* Hermetic.Calls (lib/hermetic/calls.ex); test/conformance_calls_test.exs *)
(* replays traces of this module through that module. What each peer      *)
(* decides (up, down, stop, requests, frames, handlers, timers) is        *)
(* Hermetic.Peer.Core (lib/hermetic/peer/core.ex), a pure function, and   *)
(* test/conformance_core_test.exs replays the same traces through it: see *)
(* formal/tla/README.md.                                                   *)
(*                                                                         *)
(* MaxWaiting is the call table's limit (max_waiting:). CallersDie lets a *)
(* caller's process exit while its call waits (the peer's monitor on it   *)
(* fires, and Calls.gone/2 forgets the call).                             *)
(*                                                                         *)
(* A connection comes up in steps (handshake revision 4). The server's    *)
(* handshake ends with :ready (ServerReady), and the server is then       *)
(* arriving: not up, and not the listener's. The client, on reading       *)
(* :ready, is up and says :here first (ClientUp); the server, on reading  *)
(* :here, asks the listener for the client's id (ServerHere), which       *)
(* replaces whoever held it (`holder`, `evict`, Replaced) and overtakes   *)
(* every other connection still arriving (`over`, Overtaken). A client    *)
(* can give up on a dial (Abandon) while the server's handshake goes on.  *)
(* All of the model's connections are one run of one client under one     *)
(* id, so nothing can supersede that client: it must never be told        *)
(* :replaced (NeverReplaced).                                              *)
(*                                                                         *)
(* HereFirst = TRUE is the code as it is. FALSE is the bug found by       *)
(* test/whole_test.exs: the server took the id when its handshake was     *)
(* done, before :ready, so a handshake its client had given up on         *)
(* evicted the connection the client was on. Overtake = TRUE is the code  *)
(* as it is. FALSE lets a :here that was said before a newer connection   *)
(* registered, and read after, take the id back from it.                  *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS Calls,          \* the calls callers may make, each at most once
          Infinite,       \* calls made with timeout :infinity
          MaxEpoch,       \* how many connections there can be
          MaxCalls,       \* max_calls
          AskerIsClient,  \* which side's callers call
          ForgetOnDown,   \* TRUE: as the code is. FALSE: the historical bug
          MaxWaiting,     \* max_waiting: calls one peer may wait on at once
          CallersDie,     \* a caller's process may exit while it waits
          Stops,          \* handlers are stopped from outside: a caller that
                          \* stops waiting sends {:cancel, ref}, and a handler
                          \* has a deadline (FALSE: neither, to stay small)
          Abandons,       \* the client may give up on a dial whose connection
                          \* still carries bytes (connect_timeout:); FALSE:
                          \* only on one that has dropped, to stay small
          Handshakes,     \* TRUE: the end of the handshake in steps (ready,
                          \* arriving, :here) and who holds the id. FALSE: one
                          \* step with the dial and no registry, to stay
                          \* small where calls are what is checked
          HereFirst,      \* TRUE: as the code is, the id is taken on :here.
                          \* FALSE: the bug, taken as the handshake ends
          Overtake        \* TRUE: as the code is. FALSE: a connection that
                          \* was arriving when another registered may still
                          \* register after it

ASSUME Infinite \subseteq Calls /\ MaxEpoch \in Nat \ {0} /\ MaxCalls \in Nat \ {0}
ASSUME MaxWaiting \in Nat \ {0}

Client  == 0
Servers == 1..MaxEpoch
Procs   == {Client} \cup Servers
Epochs  == 1..MaxEpoch
Askers    == IF AskerIsClient THEN {Client} ELSE Servers
Answerers == IF AskerIsClient THEN Servers ELSE {Client}

OutDir(p) == IF p = Client THEN "toS" ELSE "toC"
InDir(p)  == IF p = Client THEN "toC" ELSE "toS"

VARIABLES
  st,       \* client: "down" | "dialing" | "up" | "replaced"; server: "idle" |
            \*   "shaking" (in its handshake) | "arriving" (it has said :ready)
            \*   | "up" | "down" | "gone"
  cEp,      \* the client's current connection (0 before the first)
  alive,    \* alive[e]: the transport of connection e still carries bytes
  net,      \* net[e][dir]: frames written on connection e not yet read
  nextRef,  \* per peer process, its Hermetic.Calls table: `next`
  pending,  \*   and `waiting`, as a set of [ref, call] (who and kept are the call)
  running,  \* state.running per peer process, as the set of calls whose handler it holds
  hphase,   \* per call, its handler: "none" | "run" | "ans" (answer + DOWN in mailbox)
            \*   | "down" (only DOWN in mailbox) | "done"
  hOwner, hRef, hRes,
  cs,       \* per call, the peer's side of it: "idle" | "queued" (in the peer's mailbox)
            \*   | "sent" | "done" (the peer replied, or the caller's process call exited)
  target,   \* the peer process a call was made to
  expired,  \* its deadline (`by`) has passed
  sentEp,   \* ghost: the connection it was sent on (0: never sent)
  started,  \* ghost: a handler was started for it
  peerAns,  \* ghost: every GenServer.reply the peer made to this call's `from`
  outcome,  \* what the caller got first (later replies hit a dead alias)
  dead,     \* the caller's process has exited (it gets nothing after)
  holder,   \* the listener's registry: the server peer under the client's id (0: none)
  evict,    \* server peers the listener has told :replaced, which have not yet heard
  over      \* server peers overtaken while arriving: they may not register

\* The listener's side of who holds the id.
reg == <<holder, evict, over>>

vars == <<st, cEp, alive, net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
          cs, target, expired, sentEp, started, peerAns, outcome, dead, holder, evict, over>>

Ep(p) == IF p = Client THEN cEp ELSE p

\* send_frame/2: a write on a connection that is gone goes nowhere.
SendOn(n, p, f) ==
  IF alive[Ep(p)] THEN [n EXCEPT ![Ep(p)][OutDir(p)] = Append(@, f)] ELSE n

\* GenServer.reply(from, v), carrying as ghost `g` the call it was produced for.
\* A caller that has exited gets nothing.
Answer(c, v, g) ==
  /\ peerAns' = [peerAns EXCEPT ![c] = Append(@, [v |-> v, for |-> g])]
  /\ outcome' = [outcome EXCEPT ![c] = IF @ = "none" /\ ~dead[c] THEN v ELSE @]
  /\ cs' = [cs EXCEPT ![c] = "done"]

-----------------------------------------------------------------------------
(* Hermetic.Calls: the calls peer process p waits on. Nothing else in this *)
(* module reads or writes nextRef or pending.                              *)

\* Calls.next/1: <<"ok", the number the next call takes>>, or
\* <<"error", "busy">> when MaxWaiting wait already.
CallsNext(p) ==
  IF Cardinality(pending[p]) < MaxWaiting THEN <<"ok", nextRef[p]>> ELSE <<"error", "busy">>

\* Calls.asked/4: call r (from CallsNext) was sent for c.
CallsAsked(p, r, c) ==
  /\ r = nextRef[p] /\ Cardinality(pending[p]) < MaxWaiting
  /\ pending' = [pending EXCEPT ![p] = @ \cup {[ref |-> r, call |-> c]}]
  /\ nextRef' = [nextRef EXCEPT ![p] = r + 1]

\* Calls.answered/2 takes CallsTaken(p, r): the call waiting under r, if any.
CallsTaken(p, r) == {x \in pending[p] : x.ref = r}
CallsAnswered(p, r) ==
  /\ pending' = [pending EXCEPT ![p] = @ \ CallsTaken(p, r)]
  /\ UNCHANGED nextRef

\* Calls.gone/2: the caller of c has exited; takes every call it waits on.
CallsGone(p, c) ==
  /\ pending' = [pending EXCEPT ![p] = {x \in @ : x.call # c}]
  /\ UNCHANGED nextRef

\* Calls.ended/1: the connection ended; takes every call. Numbers go on.
CallsEnded(p) ==
  /\ pending' = [pending EXCEPT ![p] = {}]
  /\ UNCHANGED nextRef

Init ==
  /\ st = [p \in Procs |-> IF p = Client THEN "down" ELSE "idle"]
  /\ cEp = 0
  /\ alive = [e \in Epochs |-> FALSE]
  /\ net = [e \in Epochs |-> [d \in {"toS", "toC"} |-> <<>>]]
  /\ nextRef = [p \in Procs |-> 0]
  /\ pending = [p \in Procs |-> {}]
  /\ running = [p \in Procs |-> {}]
  /\ hphase = [c \in Calls |-> "none"]
  /\ hOwner = [c \in Calls |-> Client]
  /\ hRef = [c \in Calls |-> 0]
  /\ hRes = [c \in Calls |-> "none"]
  /\ cs = [c \in Calls |-> "idle"]
  /\ target = [c \in Calls |-> Client]
  /\ expired = [c \in Calls |-> FALSE]
  /\ sentEp = [c \in Calls |-> 0]
  /\ started = [c \in Calls |-> FALSE]
  /\ peerAns = [c \in Calls |-> <<>>]
  /\ outcome = [c \in Calls |-> "none"]
  /\ dead = [c \in Calls |-> FALSE]
  /\ holder = 0
  /\ evict = {}
  /\ over = {}

-----------------------------------------------------------------------------
(* Connections *)

\* Registry.register/5 for server peer e, and Admission.overtaken/3: e
\* holds the id; whoever held it and is up is told :replaced; and every
\* other peer still arriving is overtaken.
Registers(e) ==
  /\ holder' = e
  /\ evict' = IF holder \notin {0, e} /\ st[holder] = "up" THEN evict \cup {holder} ELSE evict
  /\ over' = IF Overtake
               THEN over \cup {x \in Servers \ {e} : st[x] = "arriving"}
               ELSE over

\* The connector's dial succeeds (connect/1, the listener's accept): a
\* server peer is started for the connection and begins its handshake
\* (handshake_server/2). The client waits for it. Without Handshakes the
\* handshake is one step with the dial, as if nothing could come between
\* its frames: the server is up at once, and who holds the id is left out.
Connect ==
  /\ st[Client] = "down"
  /\ cEp < MaxEpoch
  /\ LET e == cEp + 1 IN
       /\ st' = [st EXCEPT ![Client] = "dialing",
                           ![e] = IF Handshakes THEN "shaking" ELSE "up"]
       /\ cEp' = e
       /\ alive' = [alive EXCEPT ![e] = TRUE]
  /\ UNCHANGED <<net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome, dead>>
  /\ UNCHANGED reg

\* The client gives up on its dial: the connection has dropped, or (with
\* Abandons) it waited connect_timeout for a :ready that did not come.
\* It closes its end and will dial again. The server's handshake is not
\* told: it goes on.
Abandon ==
  /\ Handshakes
  /\ st[Client] = "dialing"
  /\ Abandons \/ ~alive[cEp]
  /\ st' = [st EXCEPT ![Client] = "down"]
  /\ alive' = [alive EXCEPT ![cEp] = FALSE]
  /\ UNCHANGED <<cEp, net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome, dead>>
  /\ UNCHANGED reg

\* The server's handshake is done (Hermetic.Handshake.server/5): it says
\* :ready and is arriving. With HereFirst it has only asked whether its
\* client's run may come in (Registry.check/3), and registered nothing.
\* It does this whether or not its client still waits.
ServerReady(e) ==
  /\ e \in Servers
  /\ st[e] = "shaking"
  /\ st' = [st EXCEPT ![e] = "arriving"]
  /\ net' = SendOn(net, e, [t |-> "ready"])
  /\ IF HereFirst THEN UNCHANGED reg ELSE Registers(e)
  /\ UNCHANGED <<cEp, alive, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome, dead>>

\* handle_info({:connected, ...}): the client has its :ready. It is up
\* (went_up/2), and :here is the first frame it sends.
ClientUp ==
  /\ st[Client] = "dialing"
  /\ st' = [st EXCEPT ![Client] = "up"]
  /\ IF Handshakes
       THEN /\ net[cEp]["toC"] # <<>> /\ Head(net[cEp]["toC"]).t = "ready"
            /\ net' = SendOn([net EXCEPT ![cEp]["toC"] = Tail(@)], Client, [t |-> "here"])
       ELSE UNCHANGED net
  /\ UNCHANGED <<cEp, alive, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome, dead>>
  /\ UNCHANGED reg

\* An arriving server reads :here: the listener takes it (Registers), and
\* it is up. One that was overtaken never gets here (Overtaken).
ServerHere(e) ==
  /\ e \in Servers
  /\ st[e] = "arriving" /\ e \notin over
  /\ net[e]["toS"] # <<>> /\ Head(net[e]["toS"]).t = "here"
  /\ st' = [st EXCEPT ![e] = "up"]
  /\ net' = [net EXCEPT ![e]["toS"] = Tail(@)]
  /\ IF HereFirst THEN Registers(e) ELSE UNCHANGED reg
  /\ UNCHANGED <<cEp, alive, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome, dead>>

\* An arriving server that was overtaken is closed, whatever it has read
\* or not: the listener tells it so, and refuses it if it asks.
Overtaken(e) ==
  /\ e \in over
  /\ st[e] = "arriving"
  /\ st' = [st EXCEPT ![e] = "gone"]
  /\ alive' = [alive EXCEPT ![e] = FALSE]
  /\ over' = over \ {e}
  /\ UNCHANGED <<holder, evict>>
  /\ UNCHANGED <<cEp, net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome, dead>>

\* A server that is not up by handshake_timeout, in its handshake or
\* arriving, is closed. It held nothing, and has replaced no one.
HandshakeEnd(e) ==
  /\ e \in Servers
  /\ st[e] \in {"shaking", "arriving"}
  /\ st' = [st EXCEPT ![e] = "gone"]
  /\ alive' = [alive EXCEPT ![e] = FALSE]
  /\ over' = over \ {e}
  /\ UNCHANGED <<holder, evict>>
  /\ UNCHANGED <<cEp, net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome, dead>>

\* The network drops connection e. Bytes already written may still be read
\* (TCP's buffer) until the reader notices; bytes written after are lost.
Drop(e) ==
  /\ alive[e]
  /\ alive' = [alive EXCEPT ![e] = FALSE]
  /\ UNCHANGED <<st, cEp, net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome, dead>>
  /\ UNCHANGED reg

\* What down/2 does with a peer's calls and handlers, however its
\* connection ended: it answers every call Calls.ended/1 gives back
\* :interrupted, and (faithfully) kills and forgets running.
Ends(p) ==
  LET lost == {x.call : x \in pending[p]} IN
    /\ CallsEnded(p)
    /\ peerAns' = [c \in Calls |-> IF c \in lost
                     THEN Append(peerAns[c], [v |-> "interrupted", for |-> c])
                     ELSE peerAns[c]]
    /\ outcome' = [c \in Calls |-> IF c \in lost /\ outcome[c] = "none" /\ ~dead[c]
                     THEN "interrupted" ELSE outcome[c]]
    /\ cs' = [c \in Calls |-> IF c \in lost THEN "done" ELSE cs[c]]
    /\ IF ForgetOnDown
         THEN /\ running' = [running EXCEPT ![p] = {}]
              /\ hphase' = [c \in Calls |->
                              IF c \in running[p] /\ hphase[c] = "run"
                                THEN "down" ELSE hphase[c]]
         ELSE UNCHANGED <<running, hphase>>

\* down/2, for any reason but :replaced: :closed, a send failed, silence,
\* an inbox exit. It closes its transport, and Ends.
Down(p) ==
  /\ st[p] = "up"
  /\ st' = [st EXCEPT ![p] = "down"]
  /\ alive' = [alive EXCEPT ![Ep(p)] = FALSE]
  /\ net' = [net EXCEPT ![Ep(p)][InDir(p)] = <<>>]
  /\ Ends(p)
  /\ UNCHANGED <<cEp, hOwner, hRef, hRes, target, expired, sentEp, started, dead>>
  /\ UNCHANGED reg

\* A server peer hears from the listener that another connection has its
\* id (replaced/1): it says {:replaced, proof} to its client, Ends, and
\* lingers with its link until the client closes or `linger` passes
\* (Stop).
Replaced(p) ==
  /\ p \in evict
  /\ st[p] = "up"
  /\ st' = [st EXCEPT ![p] = "down"]
  /\ net' = SendOn(net, p, [t |-> "replaced"])
  /\ Ends(p)
  /\ evict' = evict \ {p}
  /\ UNCHANGED <<holder, over>>
  /\ UNCHANGED <<cEp, alive, hOwner, hRef, hRes, target, expired, sentEp, started, dead>>

\* The client reads {:replaced, proof} on the connection it is on, and
\* believes it: it Ends. (The code then waits and dials again as the same
\* run, which the listener turns away while the id is held; the model
\* stops here, since only the controls that must fail NeverReplaced
\* reach this step.)
ClientReplaced ==
  /\ st[Client] = "up"
  /\ net[cEp]["toC"] # <<>> /\ Head(net[cEp]["toC"]).t = "replaced"
  /\ st' = [st EXCEPT ![Client] = "replaced"]
  /\ alive' = [alive EXCEPT ![cEp] = FALSE]
  /\ net' = [net EXCEPT ![cEp]["toC"] = <<>>]
  /\ Ends(Client)
  /\ UNCHANGED <<cEp, hOwner, hRef, hRes, target, expired, sentEp, started, dead>>
  /\ UNCHANGED reg

\* Noticing a dead connection: the step the peer is owed fairness for.
Notice(p) == st[p] = "up" /\ ~alive[Ep(p)] /\ Down(p)

\* A server peer's exit_soon/1 then handle_info(:stop). One that lingered
\* closes its link now.
Stop(p) ==
  /\ p \in Servers
  /\ st[p] = "down"
  /\ st' = [st EXCEPT ![p] = "gone"]
  /\ alive' = [alive EXCEPT ![p] = FALSE]
  /\ UNCHANGED <<cEp, net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome, dead>>
  /\ UNCHANGED reg

-----------------------------------------------------------------------------
(* Callers (Hermetic.call/3 and safely/1 in lib/hermetic.ex) *)

\* Hermetic.call/3: GenServer.call(peer, {:call, msg, by}). A server peer
\* that has exited is :noproc, which safely/1 makes :disconnected at once.
Issue(c, p) ==
  /\ cs[c] = "idle"
  /\ p \in Askers
  /\ st[p] # "idle"
  /\ target' = [target EXCEPT ![c] = p]
  /\ IF st[p] = "gone"
       THEN /\ cs' = [cs EXCEPT ![c] = "done"]
            /\ outcome' = [outcome EXCEPT ![c] = "disconnected"]
       ELSE /\ cs' = [cs EXCEPT ![c] = "queued"]
            /\ UNCHANGED outcome
  /\ UNCHANGED <<st, cEp, alive, net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 expired, sentEp, started, peerAns, dead>>
  /\ UNCHANGED reg

\* Time passes past `by`.
Expire(c) ==
  /\ c \notin Infinite
  /\ cs[c] \in {"queued", "sent"}
  /\ ~expired[c]
  /\ expired' = [expired EXCEPT ![c] = TRUE]
  /\ UNCHANGED <<st, cEp, alive, net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, sentEp, started, peerAns, outcome, dead>>
  /\ UNCHANGED reg

\* The caller's own GenServer.call timeout (timeout + 1 s) exits, and
\* safely/1 makes it {:error, :timeout}. Not fair: C1 must hold without it.
GiveUp(c) ==
  /\ c \notin Infinite
  /\ ~dead[c]
  /\ expired[c]
  /\ cs[c] \in {"queued", "sent"}
  /\ outcome[c] = "none"
  /\ outcome' = [outcome EXCEPT ![c] = "timeout_caller"]
  /\ UNCHANGED <<st, cEp, alive, net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, dead>>
  /\ UNCHANGED reg

\* The server peer it called exited with the request still in its mailbox:
\* the call exits, and safely/1 says :interrupted.
CallerExit(c) ==
  /\ cs[c] = "queued"
  /\ st[target[c]] = "gone"
  /\ cs' = [cs EXCEPT ![c] = "done"]
  /\ outcome' = [outcome EXCEPT ![c] = IF @ = "none" /\ ~dead[c] THEN "interrupted_exit" ELSE @]
  /\ UNCHANGED <<st, cEp, alive, net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 target, expired, sentEp, started, peerAns, dead>>
  /\ UNCHANGED reg

\* The caller's process exits while it waits (killed, say).
CallerDie(c) ==
  /\ CallersDie
  /\ cs[c] \in {"queued", "sent"}
  /\ ~dead[c]
  /\ dead' = [dead EXCEPT ![c] = TRUE]
  /\ UNCHANGED <<st, cEp, alive, net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome>>
  /\ UNCHANGED reg

-----------------------------------------------------------------------------
(* The asking peer: handle_call({:call, message, by}, ...), one action for *)
(* each way it can go                                                       *)

\* Not up: :disconnected, nothing sent.
RequestDown(c) ==
  /\ cs[c] = "queued"
  /\ st[target[c]] \notin {"up", "gone"}
  /\ Answer(c, "disconnected", c)
  /\ UNCHANGED <<net, nextRef, pending, sentEp>>
  /\ UNCHANGED <<st, cEp, alive, running, hphase, hOwner, hRef, hRes, target, expired, started, dead>>
  /\ UNCHANGED reg

\* Waited in the mailbox past its deadline: :timeout, nothing sent.
RequestLate(c) ==
  /\ cs[c] = "queued"
  /\ st[target[c]] = "up" /\ expired[c]
  /\ Answer(c, "timeout_unsent", c)
  /\ UNCHANGED <<net, nextRef, pending, sentEp>>
  /\ UNCHANGED <<st, cEp, alive, running, hphase, hOwner, hRef, hRes, target, expired, started, dead>>
  /\ UNCHANGED reg

\* Calls.next/1 says busy: max_waiting calls wait already. Nothing sent.
RequestBusy(c) ==
  /\ cs[c] = "queued"
  /\ st[target[c]] = "up" /\ ~expired[c]
  /\ CallsNext(target[c]) = <<"error", "busy">>
  /\ Answer(c, "busy", c)
  /\ UNCHANGED <<net, nextRef, pending, sentEp>>
  /\ UNCHANGED <<st, cEp, alive, running, hphase, hOwner, hRef, hRes, target, expired, started, dead>>
  /\ UNCHANGED reg

\* Calls.next/1 gives a ref; the call is sent under it; Calls.asked/4.
RequestSend(c) ==
  /\ cs[c] = "queued"
  /\ LET p == target[c]
         r == CallsNext(p)
     IN
       /\ st[p] = "up" /\ ~expired[c]
       /\ r[1] = "ok"
       /\ net' = SendOn(net, p, [t |-> "call", ref |-> r[2], g |-> c, why |-> "none"])
       /\ CallsAsked(p, r[2], c)
       /\ cs' = [cs EXCEPT ![c] = "sent"]
       /\ sentEp' = [sentEp EXCEPT ![c] = Ep(p)]
  /\ UNCHANGED <<peerAns, outcome>>
  /\ UNCHANGED <<st, cEp, alive, running, hphase, hOwner, hRef, hRes, target, expired, started, dead>>
  /\ UNCHANGED reg

HandleRequest(c) == RequestDown(c) \/ RequestLate(c) \/ RequestBusy(c) \/ RequestSend(c)

\* handle_info({:call_timeout, ref}): Calls.answered/2. The timer message
\* and its handling are one step: a stale one finds nothing waiting, and
\* refs are never reused within one peer process, so it can only do nothing.
\* No one waits for it now, so {:cancel, ref} is sent: the other side
\* stops its handler.
Timeout(c) ==
  /\ expired[c]
  /\ \E p \in Askers : \E x \in pending[p] :
       /\ x.call = c
       /\ CallsAnswered(p, x.ref)
       /\ Answer(c, "timeout", c)
       /\ net' = IF Stops
                   THEN SendOn(net, p, [t |-> "cancel", ref |-> x.ref, g |-> c, why |-> "none"])
                   ELSE net
  /\ UNCHANGED <<st, cEp, alive, running, hphase, hOwner, hRef, hRes,
                 target, expired, sentEp, started, dead>>
  /\ UNCHANGED reg

\* handle_info({:DOWN, ...}) for a caller's monitor: Calls.gone/2 takes its
\* call (forget_caller/2). No reply: there is no one to give it to; and
\* {:cancel, ref} is sent, as for a call that timed out.
CallerGone(c) ==
  /\ dead[c]
  /\ \E p \in Askers : \E x \in pending[p] :
       /\ x.call = c
       /\ CallsGone(p, c)
       /\ net' = IF Stops
                   THEN SendOn(net, p, [t |-> "cancel", ref |-> x.ref, g |-> c, why |-> "none"])
                   ELSE net
  /\ cs' = [cs EXCEPT ![c] = "done"]
  /\ UNCHANGED <<st, cEp, alive, running, hphase, hOwner, hRef, hRes,
                 target, expired, sentEp, started, peerAns, outcome, dead>>
  /\ UNCHANGED reg

-----------------------------------------------------------------------------
(* A frame arrives (handle_info for transport data, then arrived/2), one *)
(* action for each way it can go                                          *)

Incoming(p) == net[Ep(p)][InDir(p)]
InFrame(p)  == Head(Incoming(p))
Rest(p)     == [net EXCEPT ![Ep(p)][InDir(p)] = Tail(@)]
Arrives(p, t) == st[p] = "up" /\ Incoming(p) # <<>> /\ InFrame(p).t = t

\* arrived({:call, ref, message}) under max_calls: a handler starts.
DeliverRun(p) ==
  /\ Arrives(p, "call")
  /\ Cardinality(running[p]) < MaxCalls
  /\ LET f == InFrame(p) IN
       /\ net' = Rest(p)
       /\ running' = [running EXCEPT ![p] = @ \cup {f.g}]
       /\ hphase' = [hphase EXCEPT ![f.g] = "run"]
       /\ hOwner' = [hOwner EXCEPT ![f.g] = p]
       /\ hRef' = [hRef EXCEPT ![f.g] = f.ref]
       /\ started' = [started EXCEPT ![f.g] = TRUE]
  /\ UNCHANGED <<st, cEp, alive, nextRef, pending, hRes, cs, target, expired, sentEp,
                 peerAns, outcome, dead>>
  /\ UNCHANGED reg

\* arrived({:call, ref, message}) at max_calls: {:fail, ref, :busy}.
DeliverBusy(p) ==
  /\ Arrives(p, "call")
  /\ Cardinality(running[p]) >= MaxCalls
  /\ LET f == InFrame(p) IN
       net' = SendOn(Rest(p), p, [t |-> "ans", ref |-> f.ref, g |-> f.g, why |-> "busy"])
  /\ UNCHANGED <<st, cEp, alive, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome, dead>>
  /\ UNCHANGED reg

\* arrived({:reply | :fail, ref, _}) for a call that waits: Calls.answered/2
\* takes it, and its caller is answered.
DeliverAnswer(p) ==
  /\ Arrives(p, "ans")
  /\ CallsTaken(p, InFrame(p).ref) # {}
  /\ LET f == InFrame(p)
         x == CHOOSE y \in CallsTaken(p, f.ref) : TRUE
     IN
       /\ net' = Rest(p)
       /\ CallsAnswered(p, f.ref)
       /\ Answer(x.call, f.why, f.g)
  /\ UNCHANGED <<st, cEp, alive, running, hphase, hOwner, hRef, hRes, target, expired,
                 sentEp, started, dead>>
  /\ UNCHANGED reg

\* The same for a ref that waits no more (it timed out, or its caller
\* went): Calls.answered/2 finds nothing, and it is dropped.
DeliverLate(p) ==
  /\ Arrives(p, "ans")
  /\ CallsTaken(p, InFrame(p).ref) = {}
  /\ net' = Rest(p)
  /\ UNCHANGED <<st, cEp, alive, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome, dead>>
  /\ UNCHANGED reg

\* The handler running under ref r for peer process p, if any.
RunningAs(p, r) == {c \in running[p] : hOwner[c] = p /\ hRef[c] = r}

\* arrived({:cancel, ref}) for a handler it runs (Running.cancel/2): it is
\* killed and taken out of running, so its answer, or its DOWN, is
\* dropped. One it does not run (it ended, or never was) is ignored.
DeliverCancel(p) ==
  /\ Arrives(p, "cancel")
  /\ LET f == InFrame(p) IN
       /\ net' = Rest(p)
       /\ IF RunningAs(p, f.ref) # {}
            THEN LET c == CHOOSE y \in RunningAs(p, f.ref) : TRUE IN
                   /\ running' = [running EXCEPT ![p] = @ \ {c}]
                   /\ hphase' = [hphase EXCEPT ![c] = IF @ = "run" THEN "down" ELSE @]
            ELSE UNCHANGED <<running, hphase>>
  /\ UNCHANGED <<st, cEp, alive, nextRef, pending, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome, dead>>
  /\ UNCHANGED reg

Deliver(p) == DeliverRun(p) \/ DeliverBusy(p) \/ DeliverAnswer(p) \/ DeliverLate(p)
              \/ DeliverCancel(p)

-----------------------------------------------------------------------------
(* Handlers (answer/4) and what they leave in the peer's mailbox *)

\* It returns (a reply, or a rescued raise): {:answer, pid, frame} then its DOWN.
HandlerFinish(c) ==
  /\ hphase[c] = "run"
  /\ \E r \in {"reply", "raised"} : hRes' = [hRes EXCEPT ![c] = r]
  /\ hphase' = [hphase EXCEPT ![c] = "ans"]
  /\ UNCHANGED <<st, cEp, alive, net, nextRef, pending, running, hOwner, hRef,
                 cs, target, expired, sentEp, started, peerAns, outcome, dead>>
  /\ UNCHANGED reg

\* It dies without answering (a linked exit, say): only its DOWN.
HandlerDie(c) ==
  /\ hphase[c] = "run"
  /\ hphase' = [hphase EXCEPT ![c] = "down"]
  /\ UNCHANGED <<st, cEp, alive, net, nextRef, pending, running, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome, dead>>
  /\ UNCHANGED reg

HandlerEnd(c) == HandlerFinish(c) \/ HandlerDie(c)

\* handle_info({:handler_timeout, pid}) (Running.expire/2): its time ran
\* out, and it is killed and taken out of running. Its deadline is its
\* caller's (`left`), which has passed only once the caller's has, and
\* then the caller is told nothing; or `call_timeout:`, sooner, and then
\* the caller is told {:fail, ref, :timeout}. Not fair: a handler ends
\* without it (HandlerEnd).
HandlerDeadline(c) ==
  /\ Stops
  /\ hphase[c] \in {"run", "ans"}
  /\ LET q == hOwner[c] IN
       /\ st[q] = "up" /\ c \in running[q]
       /\ running' = [running EXCEPT ![q] = @ \ {c}]
       /\ \E own \in BOOLEAN :
            /\ ~own => (c \notin Infinite /\ expired[c])
            /\ net' = IF own
                        THEN SendOn(net, q, [t |-> "ans", ref |-> hRef[c], g |-> c, why |-> "timeout"])
                        ELSE net
  /\ hphase' = [hphase EXCEPT ![c] = IF @ = "run" THEN "down" ELSE @]
  /\ UNCHANGED <<st, cEp, alive, nextRef, pending, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome, dead>>
  /\ UNCHANGED reg

\* handle_info({:answer, task, frame}).
HandleAnswer(c) ==
  /\ hphase[c] = "ans"
  /\ LET q == hOwner[c] IN
       /\ st[q] # "gone"
       /\ net' = IF st[q] = "up" /\ c \in running[q]
                   THEN SendOn(net, q, [t |-> "ans", ref |-> hRef[c], g |-> c, why |-> hRes[c]])
                   ELSE net
       /\ running' = [running EXCEPT ![q] = @ \ {c}]
  /\ hphase' = [hphase EXCEPT ![c] = "down"]
  /\ UNCHANGED <<st, cEp, alive, nextRef, pending, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome, dead>>
  /\ UNCHANGED reg

\* handle_info({:DOWN, ...}) for a handler: handler_down/2.
HandleDown(c) ==
  /\ hphase[c] = "down"
  /\ LET q == hOwner[c] IN
       /\ st[q] # "gone"
       /\ net' = IF st[q] = "up" /\ c \in running[q]
                   THEN SendOn(net, q, [t |-> "ans", ref |-> hRef[c], g |-> c, why |-> "raised"])
                   ELSE net
       /\ running' = [running EXCEPT ![q] = @ \ {c}]
  /\ hphase' = [hphase EXCEPT ![c] = "done"]
  /\ UNCHANGED <<st, cEp, alive, nextRef, pending, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome, dead>>
  /\ UNCHANGED reg

-----------------------------------------------------------------------------

Next ==
  \/ Connect \/ ClientUp \/ Abandon \/ ClientReplaced
  \/ \E e \in Epochs : Drop(e)
  \/ \E p \in Procs :
       \/ Down(p) \/ Stop(p)
       \/ ServerReady(p) \/ ServerHere(p) \/ Overtaken(p) \/ HandshakeEnd(p) \/ Replaced(p)
       \/ DeliverRun(p) \/ DeliverBusy(p) \/ DeliverAnswer(p) \/ DeliverLate(p)
       \/ DeliverCancel(p)
  \/ \E c \in Calls :
       \/ \E p \in Procs : Issue(c, p)
       \/ Expire(c) \/ GiveUp(c) \/ CallerExit(c)
       \/ RequestDown(c) \/ RequestLate(c) \/ RequestBusy(c) \/ RequestSend(c)
       \/ Timeout(c) \/ CallerDie(c) \/ CallerGone(c)
       \/ HandlerFinish(c) \/ HandlerDie(c) \/ HandleAnswer(c) \/ HandleDown(c)
       \/ HandlerDeadline(c)

\* Weak fairness for the peers' own steps, handlers ending, time passing and
\* the runtime's monitors. None for the network (Connect, Drop), for a
\* spontaneous Down, for callers calling, giving up or exiting. A server
\* that has not come up does not stay so: it reads :here, is overtaken, or
\* is closed at handshake_timeout (a client that is up may have calls
\* waiting on it).
Fairness ==
  /\ WF_vars(ClientUp)
  /\ \A e \in Servers : WF_vars(ServerHere(e) \/ Overtaken(e) \/ HandshakeEnd(e))
  /\ \A p \in Procs : WF_vars(Deliver(p)) /\ WF_vars(Notice(p)) /\ WF_vars(Stop(p))
  /\ \A c \in Calls :
       /\ WF_vars(HandleRequest(c)) /\ WF_vars(Timeout(c)) /\ WF_vars(Expire(c))
       /\ WF_vars(CallerExit(c)) /\ WF_vars(CallerGone(c))
       /\ WF_vars(HandlerEnd(c)) /\ WF_vars(HandleAnswer(c)) /\ WF_vars(HandleDown(c))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What the caller sees, as the atom *)
Visible(v) ==
  CASE v = "timeout_unsent"   -> "timeout"
    [] v = "timeout_caller"   -> "timeout"
    [] v = "interrupted_exit" -> "interrupted"
    [] OTHER                  -> v

TypeOK ==
  /\ st \in [Procs -> {"down", "dialing", "up", "idle", "gone", "shaking", "arriving", "replaced"}]
  /\ st[Client] \in {"down", "dialing", "up", "replaced"}
  /\ holder \in 0..MaxEpoch /\ evict \subseteq Servers /\ over \subseteq Servers
  /\ cEp \in 0..MaxEpoch
  /\ cs \in [Calls -> {"idle", "queued", "sent", "done"}]
  /\ hphase \in [Calls -> {"none", "run", "ans", "down", "done"}]

\* C1, safety half: the peer replies to a call's `from` at most once.
ExactlyOnce == \A c \in Calls : Len(peerAns[c]) <= 1

\* C1, liveness half: every call made gets an answer, and the peer itself
\* settles it (not only the caller's own timeout). A caller that exits
\* gets nothing, but the peer still settles its call.
C1 == \A c \in Calls :
        (cs[c] # "idle") ~> ((outcome[c] # "none" \/ dead[c]) /\ cs[c] = "done")

\* C2: every answer the peer gives a caller was produced for that caller's call.
C2 == \A c \in Calls : \A i \in 1..Len(peerAns[c]) : peerAns[c][i].for = c

\* C3 (what holds today): an answer that says "it never left" is true, and a
\* call that reached a handler is answered only with something that admits it may have run.
C3 ==
  \A c \in Calls :
    /\ started[c] => sentEp[c] # 0
    /\ outcome[c] \in {"disconnected", "timeout_unsent"} => (sentEp[c] = 0 /\ ~started[c])
    /\ \A i \in 1..Len(peerAns[c]) :
         peerAns[c][i].v \in {"disconnected", "timeout_unsent", "busy"} => ~started[c]
    /\ (started[c] /\ outcome[c] # "none") =>
         Visible(outcome[c]) \in {"reply", "raised", "timeout", "interrupted"}

\* C3 as docs/spec.md wants it (red): :timeout and :interrupted only for a
\* call that left. Expected to FAIL today; see PeerC3Red.cfg.
C3Red == \A c \in Calls : Visible(outcome[c]) \in {"timeout", "interrupted"} => sentEp[c] # 0

\* F4: a peer that is not up holds no pending call, and every pending call
\* was sent on the connection the peer is on now.
F4 ==
  \A p \in Askers :
    /\ st[p] # "up" => pending[p] = {}
    /\ \A x \in pending[p] : sentEp[x.call] = Ep(p)

\* L2: at most max_calls in running, and at most max_calls handlers alive
\* per peer process (a killed handler is not alive).
MaxCallsInv ==
  \A q \in Answerers :
    /\ Cardinality(running[q]) <= MaxCalls
    /\ Cardinality({c \in Calls : hOwner[c] = q /\ hphase[c] = "run"}) <= MaxCalls

\* The call table's own laws (Hermetic.Calls), as the peer uses it: no
\* more than MaxWaiting wait, each under its own number, below next.
CallsInv ==
  \A p \in Procs :
    /\ Cardinality(pending[p]) <= MaxWaiting
    /\ \A x \in pending[p] : x.ref < nextRef[p]
    /\ \A x, y \in pending[p] : x.ref = y.ref => x = y

\* A cancel is sent only for a call whose caller has stopped waiting (it
\* has its answer, a timeout, or has exited), and it can only stop that
\* call's handler, never another's: numbers are never reused on one
\* connection.
CancelOwn ==
  \A e \in Epochs : \A d \in {"toS", "toC"} : \A i \in 1..Len(net[e][d]) :
    LET f == net[e][d][i]
        p == IF d = "toS" THEN e ELSE Client
    IN f.t = "cancel" =>
         /\ (outcome[f.g] # "none" \/ dead[f.g])
         /\ ((p = Client => cEp = e) => \A c \in RunningAs(p, f.ref) : c = f.g)

\* The model's connections are all one run of one client, so nothing can
\* supersede it: it is never told :replaced. (Told so, a client drops a
\* connection that worked, and stands by until the id is free.) With the
\* id taken before :ready (HereFirst = FALSE), a handshake the client gave
\* up on evicts the connection it is on; and without Overtake, so does a
\* :here read late.
NeverReplaced == st[Client] # "replaced"

\* One connection holds the id: every server peer that is up and is not
\* the listener's has been told so, or is about to hear.
OneHolder == \A e \in Servers : (st[e] = "up" /\ e # holder) => e \in evict

\* Arriving is not up: a server that has not read :here holds no call,
\* runs no handler, and is not the listener's.
ArrivingHoldsNothing ==
  \A e \in Servers : st[e] \in {"shaking", "arriving"} =>
    /\ pending[e] = {} /\ running[e] = {}
    /\ HereFirst => holder # e

\* A number is never used twice by one peer process: next only grows.
RefsNeverReused == [][\A p \in Procs : nextRef'[p] >= nextRef[p]]_vars

=============================================================================
