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
(* ForgetOnDown = TRUE is the code as it is (down/2 kills and forgets     *)
(* running, peer.ex 605 and 630-638). FALSE is the historical bug.        *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS Calls,          \* the calls callers may make, each at most once
          Infinite,       \* calls made with timeout :infinity
          MaxEpoch,       \* how many connections there can be
          MaxCalls,       \* max_calls
          AskerIsClient,  \* which side's callers call
          ForgetOnDown    \* TRUE: as the code is. FALSE: the historical bug

ASSUME Infinite \subseteq Calls /\ MaxEpoch \in Nat \ {0} /\ MaxCalls \in Nat \ {0}

Client  == 0
Servers == 1..MaxEpoch
Procs   == {Client} \cup Servers
Epochs  == 1..MaxEpoch
Askers    == IF AskerIsClient THEN {Client} ELSE Servers
Answerers == IF AskerIsClient THEN Servers ELSE {Client}

OutDir(p) == IF p = Client THEN "toS" ELSE "toC"
InDir(p)  == IF p = Client THEN "toC" ELSE "toS"

VARIABLES
  st,       \* client: "down" | "dialing" | "up"; server: "idle" | "up" | "down" | "gone"
  cEp,      \* the client's current connection (0 before the first)
  alive,    \* alive[e]: the transport of connection e still carries bytes
  net,      \* net[e][dir]: frames written on connection e not yet read
  nextRef,  \* state.next_ref per peer process
  pending,  \* state.pending per peer process, as a set of [ref, call]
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
  outcome   \* what the caller got first (later replies hit a dead alias)

vars == <<st, cEp, alive, net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
          cs, target, expired, sentEp, started, peerAns, outcome>>

Ep(p) == IF p = Client THEN cEp ELSE p

\* send_frame/2: a write on a connection that is gone goes nowhere.
SendOn(n, p, f) ==
  IF alive[Ep(p)] THEN [n EXCEPT ![Ep(p)][OutDir(p)] = Append(@, f)] ELSE n

\* GenServer.reply(from, v), carrying as ghost `g` the call it was produced for.
Answer(c, v, g) ==
  /\ peerAns' = [peerAns EXCEPT ![c] = Append(@, [v |-> v, for |-> g])]
  /\ outcome' = [outcome EXCEPT ![c] = IF @ = "none" THEN v ELSE @]
  /\ cs' = [cs EXCEPT ![c] = "done"]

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

-----------------------------------------------------------------------------
(* Connections *)

\* The connector's dial and handshake succeed (peer.ex 247-275, 421-458):
\* the listener starts server peer e, which goes up (up/2, went_up/1), and
\* {:connected, ...} is now on its way to the client.
Connect ==
  /\ st[Client] = "down"
  /\ cEp < MaxEpoch
  /\ LET e == cEp + 1 IN
       /\ st' = [st EXCEPT ![Client] = "dialing", ![e] = "up"]
       /\ cEp' = e
       /\ alive' = [alive EXCEPT ![e] = TRUE]
  /\ UNCHANGED <<net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome>>

\* handle_info({:connected, ...}) (peer.ex 787-797).
ClientUp ==
  /\ st[Client] = "dialing"
  /\ st' = [st EXCEPT ![Client] = "up"]
  /\ UNCHANGED <<cEp, alive, net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome>>

\* The network drops connection e. Bytes already written may still be read
\* (TCP's buffer) until the reader notices; bytes written after are lost.
Drop(e) ==
  /\ alive[e]
  /\ alive' = [alive EXCEPT ![e] = FALSE]
  /\ UNCHANGED <<st, cEp, net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome>>

\* down/2 (peer.ex 602-645), for any reason: :closed, a send failed,
\* silence, :replaced, an inbox exit. It closes its transport, answers every
\* pending call :interrupted, and (faithfully) kills and forgets running.
Down(p) ==
  /\ st[p] = "up"
  /\ LET e == Ep(p)
         lost == {x.call : x \in pending[p]}
     IN
       /\ st' = [st EXCEPT ![p] = "down"]
       /\ alive' = [alive EXCEPT ![e] = FALSE]
       /\ net' = [net EXCEPT ![e][InDir(p)] = <<>>]
       /\ pending' = [pending EXCEPT ![p] = {}]
       /\ peerAns' = [c \in Calls |-> IF c \in lost
                        THEN Append(peerAns[c], [v |-> "interrupted", for |-> c])
                        ELSE peerAns[c]]
       /\ outcome' = [c \in Calls |-> IF c \in lost /\ outcome[c] = "none"
                        THEN "interrupted" ELSE outcome[c]]
       /\ cs' = [c \in Calls |-> IF c \in lost THEN "done" ELSE cs[c]]
       /\ IF ForgetOnDown
            THEN /\ running' = [running EXCEPT ![p] = {}]
                 /\ hphase' = [c \in Calls |->
                                 IF c \in running[p] /\ hphase[c] = "run"
                                   THEN "down" ELSE hphase[c]]
            ELSE UNCHANGED <<running, hphase>>
  /\ UNCHANGED <<cEp, nextRef, hOwner, hRef, hRes, target, expired, sentEp, started>>

\* Noticing a dead connection: the step the peer is owed fairness for.
Notice(p) == st[p] = "up" /\ ~alive[Ep(p)] /\ Down(p)

\* A server peer's exit_soon/1 then handle_info(:stop) (peer.ex 511, 822).
Stop(p) ==
  /\ p \in Servers
  /\ st[p] = "down"
  /\ st' = [st EXCEPT ![p] = "gone"]
  /\ UNCHANGED <<cEp, alive, net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome>>

-----------------------------------------------------------------------------
(* Callers (lib/hermetic.ex call/3, safely/1) *)

\* Hermetic.call: GenServer.call(peer, {:call, msg, by}). A server peer that
\* has exited is :noproc, :disconnected at once (hermetic.ex 240).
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
                 expired, sentEp, started, peerAns>>

\* Time passes past `by`.
Expire(c) ==
  /\ c \notin Infinite
  /\ cs[c] \in {"queued", "sent"}
  /\ ~expired[c]
  /\ expired' = [expired EXCEPT ![c] = TRUE]
  /\ UNCHANGED <<st, cEp, alive, net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, sentEp, started, peerAns, outcome>>

\* The caller's own GenServer.call timeout (timeout + 1 s) exits, and
\* safely/1 makes it {:error, :timeout} (hermetic.ex 153, 239). Not fair:
\* C1 must hold without it.
GiveUp(c) ==
  /\ c \notin Infinite
  /\ expired[c]
  /\ cs[c] \in {"queued", "sent"}
  /\ outcome[c] = "none"
  /\ outcome' = [outcome EXCEPT ![c] = "timeout_caller"]
  /\ UNCHANGED <<st, cEp, alive, net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns>>

\* The server peer it called exited with the request still in its mailbox:
\* the call exits, and safely/1 says :interrupted (hermetic.ex 241).
CallerExit(c) ==
  /\ cs[c] = "queued"
  /\ st[target[c]] = "gone"
  /\ cs' = [cs EXCEPT ![c] = "done"]
  /\ outcome' = [outcome EXCEPT ![c] = IF @ = "none" THEN "interrupted_exit" ELSE @]
  /\ UNCHANGED <<st, cEp, alive, net, nextRef, pending, running, hphase, hOwner, hRef, hRes,
                 target, expired, sentEp, started, peerAns>>

-----------------------------------------------------------------------------
(* The asking peer *)

\* handle_call({:call, message, by}, ...) (peer.ex 677-711).
HandleRequest(c) ==
  /\ cs[c] = "queued"
  /\ LET p == target[c] IN
       /\ st[p] # "gone"
       /\ CASE st[p] # "up" ->
                 /\ Answer(c, "disconnected", c)
                 /\ UNCHANGED <<net, nextRef, pending, sentEp>>
            [] expired[c] ->
                 /\ Answer(c, "timeout_unsent", c)
                 /\ UNCHANGED <<net, nextRef, pending, sentEp>>
            [] OTHER ->
                 LET r == nextRef[p] IN
                   /\ net' = SendOn(net, p, [t |-> "call", ref |-> r, g |-> c, why |-> "none"])
                   /\ pending' = [pending EXCEPT ![p] = @ \cup {[ref |-> r, call |-> c]}]
                   /\ nextRef' = [nextRef EXCEPT ![p] = r + 1]
                   /\ cs' = [cs EXCEPT ![c] = "sent"]
                   /\ sentEp' = [sentEp EXCEPT ![c] = Ep(p)]
                   /\ UNCHANGED <<peerAns, outcome>>
  /\ UNCHANGED <<st, cEp, alive, running, hphase, hOwner, hRef, hRes, target, expired, started>>

\* handle_info({:call_timeout, ref}) (peer.ex 833-843). The timer message and
\* its handling are one step: a stale one finds nothing in pending, and refs
\* are never reused within one peer process, so it can only do nothing.
Timeout(c) ==
  /\ expired[c]
  /\ \E p \in Askers : \E x \in pending[p] :
       /\ x.call = c
       /\ pending' = [pending EXCEPT ![p] = @ \ {x}]
       /\ Answer(c, "timeout", c)
  /\ UNCHANGED <<st, cEp, alive, net, nextRef, running, hphase, hOwner, hRef, hRes,
                 target, expired, sentEp, started>>

-----------------------------------------------------------------------------
(* A frame arrives (handle_info for transport data, peer.ex 913-946) *)

Deliver(p) ==
  /\ st[p] = "up"
  /\ net[Ep(p)][InDir(p)] # <<>>
  /\ LET e  == Ep(p)
         f  == Head(net[e][InDir(p)])
         n1 == [net EXCEPT ![e][InDir(p)] = Tail(@)]
     IN
     IF f.t = "call"
       THEN \* arrived({:call, ref, message}) (peer.ex 958-979)
            /\ IF Cardinality(running[p]) < MaxCalls
                 THEN /\ net' = n1
                      /\ running' = [running EXCEPT ![p] = @ \cup {f.g}]
                      /\ hphase' = [hphase EXCEPT ![f.g] = "run"]
                      /\ hOwner' = [hOwner EXCEPT ![f.g] = p]
                      /\ hRef' = [hRef EXCEPT ![f.g] = f.ref]
                      /\ started' = [started EXCEPT ![f.g] = TRUE]
                 ELSE /\ net' = SendOn(n1, p, [t |-> "ans", ref |-> f.ref, g |-> f.g, why |-> "busy"])
                      /\ UNCHANGED <<running, hphase, hOwner, hRef, started>>
            /\ UNCHANGED <<pending, cs, peerAns, outcome>>
       ELSE \* arrived({:reply | :fail, ref, _}) (peer.ex 1009-1039)
            /\ net' = n1
            /\ IF \E x \in pending[p] : x.ref = f.ref
                 THEN LET x == CHOOSE y \in pending[p] : y.ref = f.ref IN
                        /\ pending' = [pending EXCEPT ![p] = @ \ {x}]
                        /\ Answer(x.call, f.why, f.g)
                 ELSE UNCHANGED <<pending, cs, peerAns, outcome>>
            /\ UNCHANGED <<running, hphase, hOwner, hRef, started>>
  /\ UNCHANGED <<st, cEp, alive, nextRef, hRes, target, expired, sentEp>>

-----------------------------------------------------------------------------
(* Handlers (answer/4, peer.ex 1046-1094) and what they leave in the peer's mailbox *)

\* It returns (a reply, or a rescued raise): {:answer, pid, frame} then its DOWN.
HandlerFinish(c) ==
  /\ hphase[c] = "run"
  /\ \E r \in {"reply", "raised"} : hRes' = [hRes EXCEPT ![c] = r]
  /\ hphase' = [hphase EXCEPT ![c] = "ans"]
  /\ UNCHANGED <<st, cEp, alive, net, nextRef, pending, running, hOwner, hRef,
                 cs, target, expired, sentEp, started, peerAns, outcome>>

\* It dies without answering (a linked exit, say): only its DOWN.
HandlerDie(c) ==
  /\ hphase[c] = "run"
  /\ hphase' = [hphase EXCEPT ![c] = "down"]
  /\ UNCHANGED <<st, cEp, alive, net, nextRef, pending, running, hOwner, hRef, hRes,
                 cs, target, expired, sentEp, started, peerAns, outcome>>

HandlerEnd(c) == HandlerFinish(c) \/ HandlerDie(c)

\* handle_info({:answer, task, frame}) (peer.ex 864-867).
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
                 cs, target, expired, sentEp, started, peerAns, outcome>>

\* handle_info({:DOWN, ...}) for a handler (peer.ex 884-903).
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
                 cs, target, expired, sentEp, started, peerAns, outcome>>

-----------------------------------------------------------------------------

Next ==
  \/ Connect \/ ClientUp
  \/ \E e \in Epochs : Drop(e)
  \/ \E p \in Procs : Down(p) \/ Stop(p) \/ Deliver(p)
  \/ \E c \in Calls :
       \/ \E p \in Procs : Issue(c, p)
       \/ Expire(c) \/ GiveUp(c) \/ CallerExit(c)
       \/ HandleRequest(c) \/ Timeout(c)
       \/ HandlerEnd(c) \/ HandleAnswer(c) \/ HandleDown(c)

\* Weak fairness for the peers' own steps, handlers ending, time passing and
\* the runtime's monitors. None for the network (Connect, Drop), for a
\* spontaneous Down, for callers calling, or for a caller giving up.
Fairness ==
  /\ WF_vars(ClientUp)
  /\ \A p \in Procs : WF_vars(Deliver(p)) /\ WF_vars(Notice(p)) /\ WF_vars(Stop(p))
  /\ \A c \in Calls :
       /\ WF_vars(HandleRequest(c)) /\ WF_vars(Timeout(c)) /\ WF_vars(Expire(c))
       /\ WF_vars(CallerExit(c))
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
  /\ st \in [Procs -> {"down", "dialing", "up", "idle", "gone"}]
  /\ cEp \in 0..MaxEpoch
  /\ cs \in [Calls -> {"idle", "queued", "sent", "done"}]
  /\ hphase \in [Calls -> {"none", "run", "ans", "down", "done"}]

\* C1, safety half: the peer replies to a call's `from` at most once.
ExactlyOnce == \A c \in Calls : Len(peerAns[c]) <= 1

\* C1, liveness half: every call made gets an answer, and the peer itself
\* settles it (not only the caller's own timeout).
C1 == \A c \in Calls : (cs[c] # "idle") ~> (outcome[c] # "none" /\ cs[c] = "done")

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

=============================================================================
