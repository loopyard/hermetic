------------------------------ MODULE CastsTrace ------------------------------
(***************************************************************************)
(* Casts.tla with each step labelled by the action that took it, for      *)
(* traces.sh. The label is a variable of this module only, so Casts.tla's *)
(* own checks are not slowed by it. TraceNext must name every disjunct of *)
(* Casts!Next; traces.sh fails if one is missing.                          *)
(***************************************************************************)
EXTENDS Casts

VARIABLE act

\* A step that changes nothing is left out of traces (it would only repeat).
Do(A, l) == A /\ vars' # vars /\ act' = l

\* The network and the sides fail only now and then in a trace, so it gets
\* somewhere before its connections are used up. Simulation only: the
\* guard is a coin, tossed before the action is tried.
Rarely(A, l) == RandomElement(1..12) = 1 /\ Do(A, l)

TraceInit == Init /\ act = [a |-> "Init"]

TraceNext ==
  \/ Do(Connect,  [a |-> "Connect"])
  \/ Do(CastDown, [a |-> "CastDown"])
  \/ \E sz \in Sizes : Do(CastTooBig(sz), [a |-> "CastTooBig", sz |-> sz])
  \/ \E sz \in Sizes : Do(CastBusy(sz), [a |-> "CastBusy", sz |-> sz])
  \/ \E sz \in Sizes : Do(CastSend(sz), [a |-> "CastSend", sz |-> sz])
  \/ Do(SBeat,    [a |-> "SBeat"])
  \/ Do(SAckOk,   [a |-> "SAckOk"])
  \/ Do(SAckBad,  [a |-> "SAckBad"])
  \/ Do(SNotice,  [a |-> "SNotice"])
  \/ Rarely(SStop,[a |-> "SStop"])
  \/ Do(SyncCall, [a |-> "SyncCall"])
  \/ Do(SyncDone, [a |-> "SyncDone"])
  \/ \E e \in Epochs :
       \/ Rarely(Drop(e),        [a |-> "Drop", e |-> e])
       \/ Rarely(LoseFrame(e),   [a |-> "LoseFrame", e |-> e])
       \/ Do(RNotice(e),     [a |-> "RNotice", e |-> e])
       \/ Rarely(RStop(e),       [a |-> "RStop", e |-> e])
       \/ Do(RTake(e),       [a |-> "RTake", e |-> e])
       \/ Do(RGap(e),        [a |-> "RGap", e |-> e])
       \/ Do(ROverloaded(e), [a |-> "ROverloaded", e |-> e])
       \/ Do(RBeatOk(e),     [a |-> "RBeatOk", e |-> e])
       \/ Do(RBeatGap(e),    [a |-> "RBeatGap", e |-> e])
       \/ Do(RHandle(e),     [a |-> "RHandle", e |-> e])
       \/ Do(RBeat(e),       [a |-> "RBeat", e |-> e])

TraceSpec == TraceInit /\ [][TraceNext]_<<vars, act>>

=============================================================================
