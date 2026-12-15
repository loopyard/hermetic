------------------------------ MODULE PeerTrace ------------------------------
(***************************************************************************)
(* Peer.tla with each step labelled by the action that took it, for       *)
(* traces.sh. The label is a variable of this module only, so Peer.tla's  *)
(* own checks are not slowed by it. TraceNext must name every disjunct of *)
(* Peer!Next; traces.sh fails if one is missing.                           *)
(***************************************************************************)
EXTENDS Peer

VARIABLE act

\* A step that changes nothing is left out of traces (it would only repeat).
Do(A, l) == A /\ vars' # vars /\ act' = l

\* The network, a peer going down on its own, and callers giving up or
\* exiting happen only now and then in a trace, so it gets somewhere
\* before its connections are used up. Simulation only: the guard is a
\* coin, tossed before the action is tried.
Rarely(A, l) == RandomElement(1..16) = 1 /\ Do(A, l)

\* A server notices a dead connection later than its client does, often
\* enough after the client has come back on a new one: that is when the
\* old server peer is still up to be told :replaced. Simulation only.
Slowly(A, l) == RandomElement(1..4) = 1 /\ Do(A, l)

TraceInit == Init /\ act = [a |-> "Init"]

TraceNext ==
  \/ Do(Connect,  [a |-> "Connect"])
  \/ Do(ClientUp, [a |-> "ClientUp"])
  \/ Rarely(Abandon, [a |-> "Abandon"])
  \/ Do(ClientReplaced, [a |-> "ClientReplaced"])
  \/ \E e \in Epochs : Rarely(Drop(e), [a |-> "Drop", e |-> e])
  \/ \E p \in Procs :
       \/ Do(ServerReady(p),  [a |-> "ServerReady", p |-> p])
       \/ Do(ServerHere(p),   [a |-> "ServerHere", p |-> p])
       \/ Do(Overtaken(p),    [a |-> "Overtaken", p |-> p])
       \/ Rarely(HandshakeEnd(p), [a |-> "HandshakeEnd", p |-> p])
       \/ Do(Replaced(p),     [a |-> "Replaced", p |-> p])
       \/ Rarely(Down(p),     [a |-> "Down", p |-> p])
       \/ (p = Client /\ Do(Notice(p), [a |-> "Down", p |-> p]))
       \/ (p # Client /\ Slowly(Notice(p), [a |-> "Down", p |-> p]))
       \/ Do(Stop(p),         [a |-> "Stop", p |-> p])
       \/ Do(DeliverRun(p),    [a |-> "DeliverRun", p |-> p])
       \/ Do(DeliverBusy(p),   [a |-> "DeliverBusy", p |-> p])
       \/ Do(DeliverAnswer(p), [a |-> "DeliverAnswer", p |-> p])
       \/ Do(DeliverLate(p),   [a |-> "DeliverLate", p |-> p])
       \/ Do(DeliverCancel(p), [a |-> "DeliverCancel", p |-> p])
  \/ \E c \in Calls :
       \/ \E p \in Procs : Do(Issue(c, p), [a |-> "Issue", c |-> c, p |-> p])
       \/ Rarely(Expire(c),    [a |-> "Expire", c |-> c])
       \/ Rarely(GiveUp(c),    [a |-> "GiveUp", c |-> c])
       \/ Do(CallerExit(c),    [a |-> "CallerExit", c |-> c])
       \/ Do(RequestDown(c),   [a |-> "RequestDown", c |-> c])
       \/ Do(RequestLate(c),   [a |-> "RequestLate", c |-> c])
       \/ Do(RequestBusy(c),   [a |-> "RequestBusy", c |-> c])
       \/ Do(RequestSend(c),   [a |-> "RequestSend", c |-> c])
       \/ Do(Timeout(c),       [a |-> "Timeout", c |-> c])
       \/ Rarely(CallerDie(c), [a |-> "CallerDie", c |-> c])
       \/ Do(CallerGone(c),    [a |-> "CallerGone", c |-> c])
       \/ Do(HandlerFinish(c), [a |-> "HandlerFinish", c |-> c])
       \/ Do(HandlerDie(c),    [a |-> "HandlerDie", c |-> c])
       \/ Do(HandleAnswer(c),  [a |-> "HandleAnswer", c |-> c])
       \/ Do(HandleDown(c),    [a |-> "HandleDown", c |-> c])
       \/ Rarely(HandlerDeadline(c), [a |-> "HandlerDeadline", c |-> c])

TraceSpec == TraceInit /\ [][TraceNext]_<<vars, act>>

=============================================================================
