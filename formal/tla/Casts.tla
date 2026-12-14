-------------------------------- MODULE Casts --------------------------------
(***************************************************************************)
(* Acknowledged casts (docs/spec.md L5), modelled before they are built.  *)
(*                                                                         *)
(* One direction: a sender S, which lives across connections, and one     *)
(* receiver R per connection (epoch). Casts are numbered from 1 within a  *)
(* connection; R hands them to its inbox, a FIFO a separate handler takes *)
(* one at a time, and acknowledges the highest number handled,            *)
(* cumulatively, whenever it likes. S keeps every cast not yet            *)
(* acknowledged; past the window W it answers busy. When the connection   *)
(* ends S reports what it still holds, in order, as unacknowledged for    *)
(* that epoch. Nothing is resent. Liskov & Shrira's call-streams with     *)
(* AMQP 1.0-style credit.                                                  *)
(*                                                                         *)
(* Casts are the ids 1..NumCasts, tried in that order (the same as        *)
(* symmetry reduction, but sound for liveness).                            *)
(*                                                                         *)
(* Switches: Honest = FALSE lets S ignore its window (R must close        *)
(* overloaded). LoseOne lets the network drop one cast frame (R must      *)
(* close with gap). NetFails = FALSE keeps the connection up.             *)
(* AckOnReceipt = TRUE is the deliberately broken receiver.               *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS NumCasts,      \* casts the caller makes, each at most once
          W,             \* the window R announces in the handshake
          MaxEpoch,      \* how many connections there can be
          Honest,        \* S keeps to the window
          LoseOne,       \* the network may drop one cast frame mid-stream
          NetFails,      \* connections may drop and either side may stop
          AckOnReceipt   \* broken: R acks what it received, not what it handled

ASSUME NumCasts \in Nat /\ W \in Nat \ {0} /\ MaxEpoch \in Nat \ {0}

Casts  == 1..NumCasts
Epochs == 1..MaxEpoch
Range(s) == {s[i] : i \in DOMAIN s}

VARIABLES
  sSt, sEp,      \* S: "down" | "up", and its current connection (0 before the first)
  next,          \* S: the number of the last cast sent on this connection
  lastAcked,     \* S: the highest ack received on this connection
  unacked,       \* S: <<[n, c]>> sent and not acknowledged, in order
  alive,         \* alive[e]: connection e still carries bytes
  toR, toS,      \* frames written on connection e, not yet read
  rSt,           \* rSt[e]: R of connection e: "idle" | "up" | "down"
  received,      \* the number of the last cast R took in
  inbox,         \* <<[n, c]>> taken in, not yet handled
  handledSeq,    \* the number of the last cast R's handler handled
  lastAckSent,
  rWhy, sWhy,    \* why each side closed connection e
  lostOne,       \* the network has used its one frame drop
  answer,        \* what cast(c) answered: "none" | "ok" | "busy" | "disconnected"
  sync,          \* the last sync: [st, ep, upto]
  \* history
  sent,          \* sent[e]: the casts sent on connection e, in order
  handled,       \* handled[e]: the casts R of connection e handled, in order
  acked,         \* casts S saw acknowledged
  reported       \* reported[e]: what S reported unacknowledged when e ended

vars == <<sSt, sEp, next, lastAcked, unacked, alive, toR, toS, rSt, received, inbox,
          handledSeq, lastAckSent, rWhy, sWhy, lostOne, answer, sync,
          sent, handled, acked, reported>>

rVars == <<rSt, received, inbox, handledSeq, lastAckSent, rWhy>>
hist  == <<sent, handled, acked, reported>>

Init ==
  /\ sSt = "down" /\ sEp = 0 /\ next = 0 /\ lastAcked = 0 /\ unacked = <<>>
  /\ alive = [e \in Epochs |-> FALSE]
  /\ toR = [e \in Epochs |-> <<>>]
  /\ toS = [e \in Epochs |-> <<>>]
  /\ rSt = [e \in Epochs |-> "idle"]
  /\ received = [e \in Epochs |-> 0]
  /\ inbox = [e \in Epochs |-> <<>>]
  /\ handledSeq = [e \in Epochs |-> 0]
  /\ lastAckSent = [e \in Epochs |-> 0]
  /\ rWhy = [e \in Epochs |-> "none"]
  /\ sWhy = [e \in Epochs |-> "none"]
  /\ lostOne = FALSE
  /\ answer = [c \in Casts |-> "none"]
  /\ sync = [st |-> "none", ep |-> 0, upto |-> 0]
  /\ sent = [e \in Epochs |-> <<>>]
  /\ handled = [e \in Epochs |-> <<>>]
  /\ acked = {}
  /\ reported = [e \in Epochs |-> <<>>]

-----------------------------------------------------------------------------
(* Connections *)

\* Dial and handshake: both sides start at 0 with empty buffers; R's window is W.
Connect ==
  /\ sSt = "down"
  /\ sEp < MaxEpoch
  /\ LET e == sEp + 1 IN
       /\ sSt' = "up" /\ sEp' = e /\ next' = 0 /\ lastAcked' = 0
       /\ alive' = [alive EXCEPT ![e] = TRUE]
       /\ rSt' = [rSt EXCEPT ![e] = "up"]
  /\ UNCHANGED <<unacked, toR, toS, received, inbox, handledSeq, lastAckSent, rWhy, sWhy,
                 lostOne, answer, sync>>
  /\ UNCHANGED hist

\* The network drops connection e. Frames already written may still be read
\* until the reader notices; frames written after go nowhere.
Drop(e) ==
  /\ NetFails
  /\ alive[e]
  /\ alive' = [alive EXCEPT ![e] = FALSE]
  /\ UNCHANGED <<sSt, sEp, next, lastAcked, unacked, toR, toS, lostOne, answer, sync>>
  /\ UNCHANGED rVars /\ UNCHANGED <<sWhy>> /\ UNCHANGED hist

\* The switch: the network loses one cast frame (impossible over TCP).
LoseFrame(e) ==
  /\ LoseOne /\ ~lostOne
  /\ \E i \in DOMAIN toR[e] :
       toR' = [toR EXCEPT ![e] = SubSeq(@, 1, i - 1) \o SubSeq(@, i + 1, Len(@))]
  /\ lostOne' = TRUE
  /\ UNCHANGED <<sSt, sEp, next, lastAcked, unacked, alive, toS, answer, sync>>
  /\ UNCHANGED rVars /\ UNCHANGED <<sWhy>> /\ UNCHANGED hist

\* S's connection ends, for any reason: it reports exactly what it holds,
\* in order, as unacknowledged, and forgets it. A sync waiting is interrupted.
SDown(why) ==
  /\ sSt = "up"
  /\ LET e == sEp IN
       /\ sSt' = "down"
       /\ sWhy' = [sWhy EXCEPT ![e] = why]
       /\ reported' = [reported EXCEPT ![e] = [i \in DOMAIN unacked |-> unacked[i].c]]
       /\ unacked' = <<>>
       /\ alive' = [alive EXCEPT ![e] = FALSE]
       /\ toS' = [toS EXCEPT ![e] = <<>>]
       /\ sync' = IF sync.st = "waiting" THEN [sync EXCEPT !.st = "interrupted"] ELSE sync
  /\ UNCHANGED <<sEp, next, lastAcked, toR, lostOne, answer, sent, handled, acked>>
  /\ UNCHANGED rVars

SNotice == sSt = "up" /\ ~alive[sEp] /\ SDown("drop")      \* fair: a drop is always noticed
SStop   == NetFails /\ SDown("stop")         \* S stops, or goes silent

\* R's connection ends: its inbox is thrown away (those casts are in S's
\* unacked, as R never acknowledged them).
RDown(e, why) ==
  /\ rSt[e] = "up"
  /\ rSt' = [rSt EXCEPT ![e] = "down"]
  /\ rWhy' = [rWhy EXCEPT ![e] = why]
  /\ inbox' = [inbox EXCEPT ![e] = <<>>]
  /\ alive' = [alive EXCEPT ![e] = FALSE]
  /\ toR' = [toR EXCEPT ![e] = <<>>]
  /\ UNCHANGED <<sSt, sEp, next, lastAcked, unacked, toS, received, handledSeq, lastAckSent,
                 sWhy, lostOne, answer, sync>>
  /\ UNCHANGED hist

RNotice(e) == ~alive[e] /\ RDown(e, "drop")
RStop(e)   == NetFails /\ RDown(e, "stop")

-----------------------------------------------------------------------------
(* The sender *)

\* cast(c): the caller's next cast.
Cast ==
  /\ \E c \in Casts :
       /\ answer[c] = "none"
       /\ \A d \in 1..(c - 1) : answer[d] # "none"
       /\ CASE sSt # "up" ->
                 /\ answer' = [answer EXCEPT ![c] = "disconnected"]
                 /\ UNCHANGED <<next, unacked, toR, sent>>
            [] Honest /\ Len(unacked) >= W ->
                 /\ answer' = [answer EXCEPT ![c] = "busy"]
                 /\ UNCHANGED <<next, unacked, toR, sent>>
            [] OTHER ->
                 LET n == next + 1 IN
                   /\ next' = n
                   /\ unacked' = Append(unacked, [n |-> n, c |-> c])
                   /\ toR' = IF alive[sEp]
                               THEN [toR EXCEPT ![sEp] = Append(@, [n |-> n, c |-> c])]
                               ELSE toR
                   /\ sent' = [sent EXCEPT ![sEp] = Append(@, c)]
                   /\ answer' = [answer EXCEPT ![c] = "ok"]
  /\ UNCHANGED <<sSt, sEp, lastAcked, alive, toS, lostOne, sync, handled, acked, reported>>
  /\ UNCHANGED rVars /\ UNCHANGED <<sWhy>>

\* S reads Ack(n): it must lie between what was acked and what was sent.
SAck ==
  /\ sSt = "up"
  /\ toS[sEp] # <<>>
  /\ LET n == Head(toS[sEp]) IN
       IF n < lastAcked \/ n > next
         THEN SDown("hostile")
         ELSE LET k == Cardinality({i \in DOMAIN unacked : unacked[i].n <= n}) IN
              /\ toS' = [toS EXCEPT ![sEp] = Tail(@)]
              /\ acked' = acked \cup {unacked[i].c : i \in 1..k}
              /\ unacked' = SubSeq(unacked, k + 1, Len(unacked))
              /\ lastAcked' = n
              /\ UNCHANGED <<sSt, sEp, next, alive, toR, lostOne, answer, sync,
                             sent, handled, reported>>
              /\ UNCHANGED rVars /\ UNCHANGED <<sWhy>>

\* sync(): ok once every cast made before it on this connection is acked.
SyncCall ==
  /\ sync.st # "waiting"
  /\ sync' = IF sSt = "up" THEN [st |-> "waiting", ep |-> sEp, upto |-> next]
                           ELSE [st |-> "disconnected", ep |-> sEp, upto |-> 0]
  /\ UNCHANGED <<sSt, sEp, next, lastAcked, unacked, alive, toR, toS, lostOne, answer>>
  /\ UNCHANGED rVars /\ UNCHANGED <<sWhy>> /\ UNCHANGED hist

SyncDone ==
  /\ sync.st = "waiting"
  /\ sSt = "up" /\ sEp = sync.ep /\ lastAcked >= sync.upto
  /\ sync' = [sync EXCEPT !.st = "ok"]
  /\ UNCHANGED <<sSt, sEp, next, lastAcked, unacked, alive, toR, toS, lostOne, answer>>
  /\ UNCHANGED rVars /\ UNCHANGED <<sWhy>> /\ UNCHANGED hist

-----------------------------------------------------------------------------
(* The receiver of connection e *)

\* R reads Cast(n, c).
RCast(e) ==
  /\ rSt[e] = "up"
  /\ toR[e] # <<>>
  /\ LET f == Head(toR[e]) IN
       CASE f.n # received[e] + 1 -> RDown(e, "gap")
         [] Len(inbox[e]) >= W    -> RDown(e, "overloaded")
         [] OTHER ->
              /\ toR' = [toR EXCEPT ![e] = Tail(@)]
              /\ received' = [received EXCEPT ![e] = f.n]
              /\ inbox' = [inbox EXCEPT ![e] = Append(@, f)]
              /\ UNCHANGED <<sSt, sEp, next, lastAcked, unacked, alive, toS, rSt,
                             handledSeq, lastAckSent, rWhy, sWhy, lostOne, answer, sync>>
              /\ UNCHANGED hist

\* The handler takes the head of the inbox and handles it.
RHandle(e) ==
  /\ rSt[e] = "up"
  /\ inbox[e] # <<>>
  /\ LET f == Head(inbox[e]) IN
       /\ handled' = [handled EXCEPT ![e] = Append(@, f.c)]
       /\ handledSeq' = [handledSeq EXCEPT ![e] = f.n]
       /\ inbox' = [inbox EXCEPT ![e] = Tail(@)]
  /\ UNCHANGED <<sSt, sEp, next, lastAcked, unacked, alive, toR, toS, rSt, received,
                 lastAckSent, rWhy, sWhy, lostOne, answer, sync, sent, acked, reported>>

\* R acknowledges, cumulatively, whenever it likes (inbox idle, half a
\* window, a heartbeat).
AckPoint(e) == IF AckOnReceipt THEN received[e] ELSE handledSeq[e]

RAck(e) ==
  /\ rSt[e] = "up"
  /\ AckPoint(e) > lastAckSent[e]
  /\ lastAckSent' = [lastAckSent EXCEPT ![e] = AckPoint(e)]
  /\ toS' = IF alive[e] THEN [toS EXCEPT ![e] = Append(@, AckPoint(e))] ELSE toS
  /\ UNCHANGED <<sSt, sEp, next, lastAcked, unacked, alive, toR, rSt, received, inbox,
                 handledSeq, rWhy, sWhy, lostOne, answer, sync>>
  /\ UNCHANGED hist

-----------------------------------------------------------------------------

Next ==
  \/ Connect \/ Cast \/ SAck \/ SNotice \/ SStop \/ SyncCall \/ SyncDone
  \/ \E e \in Epochs :
       Drop(e) \/ LoseFrame(e) \/ RNotice(e) \/ RStop(e) \/ RCast(e) \/ RHandle(e) \/ RAck(e)

\* Weak fairness for both sides' own steps, the handler, and a drop being
\* noticed. None for the network, a side stopping, or the caller.
Fairness ==
  /\ WF_vars(SAck) /\ WF_vars(SNotice) /\ WF_vars(SyncDone)
  /\ \A e \in Epochs :
       WF_vars(RCast(e)) /\ WF_vars(RHandle(e)) /\ WF_vars(RAck(e)) /\ WF_vars(RNotice(e))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Properties *)

Reported   == UNION {Range(reported[e]) : e \in Epochs}
HandledSet == UNION {Range(handled[e]) : e \in Epochs}
SentSet    == UNION {Range(sent[e]) : e \in Epochs}
EpochOf(c) == CHOOSE e \in Epochs : c \in Range(sent[e])
Ended(e)   == e < sEp \/ (e = sEp /\ sSt = "down")

TypeOK ==
  /\ sSt \in {"down", "up"} /\ sEp \in 0..MaxEpoch
  /\ answer \in [Casts -> {"none", "ok", "busy", "disconnected"}]
  /\ rSt \in [Epochs -> {"idle", "up", "down"}]
  /\ sync.st \in {"none", "waiting", "ok", "interrupted", "disconnected"}

\* A1, safety: an ok cast is never both acked and reported, and once its
\* connection has ended it is one of them. What is reported for a connection
\* is exactly what it sent after the acked prefix, in order.
A1 ==
  /\ \A c \in Casts :
       /\ (c \in acked \cup Reported) => answer[c] = "ok"
       /\ ~(c \in acked /\ c \in Reported)
       /\ (answer[c] = "ok" /\ Ended(EpochOf(c))) => c \in acked \cup Reported
  /\ \A e \in Epochs : Ended(e) =>
       \E k \in 0..Len(sent[e]) :
         /\ \A i \in 1..k : sent[e][i] \in acked
         /\ reported[e] = SubSeq(sent[e], k + 1, Len(sent[e]))

\* A1, liveness.
A1Live == \A c \in Casts : answer[c] = "ok" ~> (c \in acked \cup Reported)

\* A2: an ack is never ahead of the handler.
A2 == acked \subseteq HandledSet

\* A3 (control, must fail): "reported => not handled". The ack can be what was lost.
A3Red == Reported \cap HandledSet = {}

\* A4: within a connection R handles a prefix of what S sent, in order, each
\* once; across connections a cast is handled at most once.
A4 ==
  /\ \A e \in Epochs :
       /\ Len(handled[e]) <= Len(sent[e])
       /\ handled[e] = SubSeq(sent[e], 1, Len(handled[e]))
  /\ \A c \in Casts : Cardinality({e \in Epochs : c \in Range(handled[e])}) <= 1

\* A5: busy and disconnected mean never sent, so never handled.
A5 == \A c \in Casts : answer[c] \in {"busy", "disconnected"} => c \notin SentSet \cup HandledSet

\* A6: the window bounds both sides.
InboxBound == \A e \in Epochs : Len(inbox[e]) <= W
A6 == Len(unacked) <= W /\ InboxBound

\* An honest sender on an in-order link never meets gap, overloaded or hostile.
Clean ==
  /\ \A e \in Epochs : rWhy[e] # "overloaded" /\ sWhy[e] # "hostile"
  /\ ~LoseOne => \A e \in Epochs : rWhy[e] # "gap"

\* Witness (must fail with LoseOne): the gap is in fact detected.
NoGap == \A e \in Epochs : rWhy[e] # "gap"

\* A8: sync ok means every cast before it on that connection was handled.
A8 == sync.st = "ok" => \A i \in 1..sync.upto : sent[sync.ep][i] \in HandledSet

SyncLive == sync.st = "waiting" ~> sync.st # "waiting"

\* A full window always drains (or the connection ends, which empties it).
Drain == Len(unacked) >= W ~> Len(unacked) < W

\* With the connection staying up: every ok cast is acked.
AllAcked == \A c \in Casts : answer[c] = "ok" ~> c \in acked

=============================================================================
