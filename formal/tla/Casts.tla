-------------------------------- MODULE Casts --------------------------------
(***************************************************************************)
(* Acknowledged casts (docs/spec.md L5): the rules in Hermetic.Casts.    *)
(* test/conformance_casts_test.exs replays traces of this module through   *)
(* lib/hermetic/casts.ex, action by action (see formal/tla/README.md).     *)
(*                                                                         *)
(* One direction: a sender S, which lives across connections, and one     *)
(* receiver R per connection (epoch). Casts are numbered from 1 within a  *)
(* connection; R hands them to its inbox, a FIFO a separate handler takes *)
(* one at a time, and acknowledges the highest number handled,            *)
(* cumulatively: at once when it is due (all received handled, or half a  *)
(* window since the last), and on every heartbeat. S's heartbeat says how *)
(* many it has sent, so a lost last cast shows as a gap. S keeps every    *)
(* cast not yet acknowledged; past the window W it answers busy. When the *)
(* connection ends S reports what it still holds, in order, as           *)
(* unacknowledged for that epoch (Casts.unacknowledged/1). Nothing         *)
(* is resent. Liskov & Shrira's call-streams with                       *)
(* AMQP 1.0-style credit.                                                  *)
(*                                                                         *)
(* Casts are the ids 1..NumCasts, tried in that order (the same as        *)
(* symmetry reduction, but sound for liveness).                            *)
(*                                                                         *)
(* Each cast has a size, its bytes on the wire, chosen from Sizes as it  *)
(* is tried. R announces a window of W casts and WB bytes; S keeps within *)
(* the smaller of that and its own limits, OwnW and OwnWB, so it never    *)
(* holds more than its own limits whatever R said. A cast past the byte   *)
(* window is busy; one bigger than the whole byte window is toobig, and   *)
(* is never sent. R closes as overloaded a cast past either of its own.   *)
(*                                                                         *)
(* Switches: Honest = FALSE lets S ignore its window (R must close        *)
(* overloaded). LoseOne lets the network drop one cast frame (R must      *)
(* close with gap). NetFails = FALSE keeps the connection up.             *)
(* AckOnReceipt = TRUE is the deliberately broken receiver. Beats = FALSE *)
(* leaves heartbeats out, only to keep the three-connection check small.  *)
(* HonestBytes = FALSE is a sender that keeps to the count and ignores    *)
(* the bytes, as Hermetic did before revision 3: R must close it as       *)
(* overloaded (the control for L5).                                        *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS NumCasts,      \* casts the caller makes, each at most once
          W,             \* the window R announces in the handshake
          MaxEpoch,      \* how many connections there can be
          Honest,        \* S keeps to the window
          LoseOne,       \* the network may drop one cast frame mid-stream
          NetFails,      \* connections may drop and either side may stop
          AckOnReceipt,  \* broken: R acks what it received, not what it handled
          Beats,         \* heartbeats are sent (FALSE only to keep a big check small)
          Sizes,         \* the sizes a cast can have, in bytes
          WB,            \* the bytes R announces in the handshake
          OwnW, OwnWB,   \* S's own limits: max_casts and max_cast_bytes
          HonestBytes    \* S keeps to the byte window (FALSE: the control)

ASSUME NumCasts \in Nat /\ W \in Nat \ {0} /\ MaxEpoch \in Nat \ {0}
ASSUME Sizes \subseteq Nat \ {0} /\ WB \in Nat \ {0} /\ OwnW \in Nat \ {0} /\ OwnWB \in Nat \ {0}

Min(a, b) == IF a < b THEN a ELSE b

\* The window S keeps to: the smaller of what R said and its own limits.
SW == Min(W, OwnW)
SB == Min(WB, OwnWB)

\* The bytes of a sequence of [n, c, sz].
RECURSIVE Bytes(_)
Bytes(q) == IF q = <<>> THEN 0 ELSE Head(q).sz + Bytes(Tail(q))

Casts  == 1..NumCasts
Epochs == 1..MaxEpoch
Range(s) == {s[i] : i \in DOMAIN s}

VARIABLES
  sSt, sEp,      \* S: "down" | "up", and its current connection (0 before the first)
  next,          \* S: the number of the last cast sent on this connection
  lastAcked,     \* S: the highest ack received on this connection
  unacked,       \* S: <<[n, c, sz]>> sent and not acknowledged, in order
  alive,         \* alive[e]: connection e still carries bytes
  toR, toS,      \* frames written on connection e, not yet read
  rSt,           \* rSt[e]: R of connection e: "idle" | "up" | "down"
  received,      \* the number of the last cast R took in
  inbox,         \* <<[n, c, sz]>> taken in, not yet handled
  handledSeq,    \* the number of the last cast R's handler handled
  lastAckSent,
  rWhy, sWhy,    \* why each side closed connection e
  lostOne,       \* the network has used its one frame drop
  answer,        \* what cast(c) answered: "none" | "ok" | "busy" | "toobig" | "disconnected"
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
       /\ toR[e][i].t = "cast"
       /\ toR' = [toR EXCEPT ![e] = SubSeq(@, 1, i - 1) \o SubSeq(@, i + 1, Len(@))]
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
(* The sender. Each action below is one function of Hermetic.Casts, or one *)
(* outcome of it; conformance_casts_test.exs replays traces of them.       *)

CastFrame(n, c, sz) == [t |-> "cast", n |-> n, c |-> c, sz |-> sz]
BeatFrame(n)    == [t |-> "beat", n |-> n]

\* The caller's next cast is c (casts are tried in order).
Turn(c) == answer[c] = "none" /\ \A d \in 1..(c - 1) : answer[d] # "none"

\* cast(c) while down: disconnected, nothing sent.
CastDown ==
  /\ sSt # "up"
  /\ \E c \in Casts : Turn(c) /\ answer' = [answer EXCEPT ![c] = "disconnected"]
  /\ UNCHANGED <<sSt, sEp, next, lastAcked, unacked, alive, toR, toS, lostOne, sync>>
  /\ UNCHANGED rVars /\ UNCHANGED <<sWhy>> /\ UNCHANGED hist

\* What Casts.next/2 weighs, for a cast of sz bytes: a whole window of
\* casts unacknowledged; sz more bytes past the byte window; sz past the
\* whole byte window. A sender that ignores the bytes (HonestBytes =
\* FALSE) weighs only the count.
CountFull     == Len(unacked) >= SW
BytesOver(sz) == HonestBytes /\ Bytes(unacked) + sz > SB
TooBig(sz)    == HonestBytes /\ sz > SB

\* Casts.next/2 says toobig: it could never be sent. Nothing sent.
CastTooBig(sz) ==
  /\ sSt = "up" /\ Honest /\ TooBig(sz)
  /\ \E c \in Casts : Turn(c) /\ answer' = [answer EXCEPT ![c] = "toobig"]
  /\ UNCHANGED <<sSt, sEp, next, lastAcked, unacked, alive, toR, toS, lostOne, sync>>
  /\ UNCHANGED rVars /\ UNCHANGED <<sWhy>> /\ UNCHANGED hist

\* Casts.next/2 says busy: a whole window is unacknowledged, in casts or
\* in bytes. Nothing sent.
CastBusy(sz) ==
  /\ sSt = "up" /\ Honest /\ ~TooBig(sz) /\ (CountFull \/ BytesOver(sz))
  /\ \E c \in Casts : Turn(c) /\ answer' = [answer EXCEPT ![c] = "busy"]
  /\ UNCHANGED <<sSt, sEp, next, lastAcked, unacked, alive, toR, toS, lostOne, sync>>
  /\ UNCHANGED rVars /\ UNCHANGED <<sWhy>> /\ UNCHANGED hist

\* Casts.next/2 then Casts.sent/4: numbered next + 1, written, held with
\* its size. A write on a connection the network has dropped goes nowhere.
CastSend(sz) ==
  /\ sSt = "up" /\ (~Honest \/ (~TooBig(sz) /\ ~CountFull /\ ~BytesOver(sz)))
  /\ \E c \in Casts :
       /\ Turn(c)
       /\ LET n == next + 1 IN
            /\ next' = n
            /\ unacked' = Append(unacked, [n |-> n, c |-> c, sz |-> sz])
            /\ toR' = IF alive[sEp]
                        THEN [toR EXCEPT ![sEp] = Append(@, CastFrame(n, c, sz))]
                        ELSE toR
            /\ sent' = [sent EXCEPT ![sEp] = Append(@, c)]
            /\ answer' = [answer EXCEPT ![c] = "ok"]
  /\ UNCHANGED <<sSt, sEp, lastAcked, alive, toS, lostOne, sync, handled, acked, reported>>
  /\ UNCHANGED rVars /\ UNCHANGED <<sWhy>>

Cast == CastDown \/ \E sz \in Sizes : CastTooBig(sz) \/ CastBusy(sz) \/ CastSend(sz)

\* S's heartbeat carries how many casts it has sent (beat/2 in the peer:
\* sending.next). At most one heartbeat with the same count is in flight,
\* which keeps the state space finite and loses nothing: a second would
\* say the same.
SBeat ==
  /\ Beats
  /\ sSt = "up" /\ alive[sEp]
  /\ ~(toR[sEp] # <<>> /\ toR[sEp][Len(toR[sEp])] = BeatFrame(next))
  /\ toR' = [toR EXCEPT ![sEp] = Append(@, BeatFrame(next))]
  /\ UNCHANGED <<sSt, sEp, next, lastAcked, unacked, alive, toS, lostOne, answer, sync>>
  /\ UNCHANGED rVars /\ UNCHANGED <<sWhy>> /\ UNCHANGED hist

\* S reads an acknowledgement n (an {:ack, n} or the count on a heartbeat):
\* Casts.acked/2. It must lie between what was acked and what was sent.
SAckOk ==
  /\ sSt = "up"
  /\ toS[sEp] # <<>>
  /\ LET n == Head(toS[sEp]) IN
       /\ lastAcked <= n /\ n <= next
       /\ LET k == Cardinality({i \in DOMAIN unacked : unacked[i].n <= n}) IN
            /\ toS' = [toS EXCEPT ![sEp] = Tail(@)]
            /\ acked' = acked \cup {unacked[i].c : i \in 1..k}
            /\ unacked' = SubSeq(unacked, k + 1, Len(unacked))
            /\ lastAcked' = n
  /\ UNCHANGED <<sSt, sEp, next, alive, toR, lostOne, answer, sync, sent, handled, reported>>
  /\ UNCHANGED rVars /\ UNCHANGED <<sWhy>>

\* Casts.acked/2 says bad_ack: the connection ends.
SAckBad ==
  /\ sSt = "up"
  /\ toS[sEp] # <<>>
  /\ LET n == Head(toS[sEp]) IN n < lastAcked \/ n > next
  /\ SDown("hostile")

SAck == SAckOk \/ SAckBad

\* sync(): ok once every cast made before it on this connection is acked.
SyncCall ==
  /\ sync.st # "waiting"
  /\ sync' = IF sSt = "up" THEN [st |-> "waiting", ep |-> sEp, upto |-> next]
                           ELSE [st |-> "disconnected", ep |-> sEp, upto |-> 0]
  /\ UNCHANGED <<sSt, sEp, next, lastAcked, unacked, alive, toR, toS, lostOne, answer>>
  /\ UNCHANGED rVars /\ UNCHANGED <<sWhy>> /\ UNCHANGED hist

\* Casts.settled?/2.
SyncDone ==
  /\ sync.st = "waiting"
  /\ sSt = "up" /\ sEp = sync.ep /\ lastAcked >= sync.upto
  /\ sync' = [sync EXCEPT !.st = "ok"]
  /\ UNCHANGED <<sSt, sEp, next, lastAcked, unacked, alive, toR, toS, lostOne, answer>>
  /\ UNCHANGED rVars /\ UNCHANGED <<sWhy>> /\ UNCHANGED hist

-----------------------------------------------------------------------------
(* The receiver of connection e *)

IsCast(e) == rSt[e] = "up" /\ toR[e] # <<>> /\ Head(toR[e]).t = "cast"
IsBeat(e) == rSt[e] = "up" /\ toR[e] # <<>> /\ Head(toR[e]).t = "beat"

\* R's own window, in casts and bytes, for frame f.
Fits(e, f) == Len(inbox[e]) < W /\ Bytes(inbox[e]) + f.sz <= WB

\* Casts.arrived/3 takes the next number into the inbox, with its size.
RTake(e) ==
  /\ IsCast(e)
  /\ LET f == Head(toR[e]) IN
       /\ f.n = received[e] + 1 /\ Fits(e, f)
       /\ toR' = [toR EXCEPT ![e] = Tail(@)]
       /\ received' = [received EXCEPT ![e] = f.n]
       /\ inbox' = [inbox EXCEPT ![e] = Append(@, [n |-> f.n, c |-> f.c, sz |-> f.sz])]
  /\ UNCHANGED <<sSt, sEp, next, lastAcked, unacked, alive, toS, rSt,
                 handledSeq, lastAckSent, rWhy, sWhy, lostOne, answer, sync>>
  /\ UNCHANGED hist

\* Casts.arrived/3 says gap: a number skipped.
RGap(e) ==
  /\ IsCast(e)
  /\ Head(toR[e]).n # received[e] + 1
  /\ RDown(e, "gap")

\* Casts.arrived/3 says overloaded: the sender ignored the window, in
\* casts or in bytes.
ROverloaded(e) ==
  /\ IsCast(e)
  /\ Head(toR[e]).n = received[e] + 1 /\ ~Fits(e, Head(toR[e]))
  /\ RDown(e, "overloaded")

\* Casts.check/2 on a heartbeat: everything the sender says it sent is here.
RBeatOk(e) ==
  /\ IsBeat(e)
  /\ Head(toR[e]).n = received[e]
  /\ toR' = [toR EXCEPT ![e] = Tail(@)]
  /\ UNCHANGED <<sSt, sEp, next, lastAcked, unacked, alive, toS, rSt, received, inbox,
                 handledSeq, lastAckSent, rWhy, sWhy, lostOne, answer, sync>>
  /\ UNCHANGED hist

\* Casts.check/2 says gap: fewer here than sent, even if the lost one was
\* the last.
RBeatGap(e) ==
  /\ IsBeat(e)
  /\ Head(toR[e]).n # received[e]
  /\ RDown(e, "gap")

RCast(e) == RTake(e) \/ RGap(e) \/ ROverloaded(e) \/ RBeatOk(e) \/ RBeatGap(e)

\* Casts.due/1: an acknowledgement is due when everything received has
\* been handled, or half a window (at least one) has been since the last.
Half == IF W \div 2 > 1 THEN W \div 2 ELSE 1
Due(e, h) == h > lastAckSent[e] /\ (h = received[e] \/ h - lastAckSent[e] >= Half)

\* The handler takes the head of the inbox and handles it (Casts.handled/2);
\* if an acknowledgement is then due (Casts.due/1) it is sent at once.
RHandle(e) ==
  /\ rSt[e] = "up"
  /\ inbox[e] # <<>>
  /\ LET f == Head(inbox[e]) IN
       /\ handled' = [handled EXCEPT ![e] = Append(@, f.c)]
       /\ handledSeq' = [handledSeq EXCEPT ![e] = f.n]
       /\ inbox' = [inbox EXCEPT ![e] = Tail(@)]
       /\ IF Due(e, f.n)
            THEN /\ lastAckSent' = [lastAckSent EXCEPT ![e] = f.n]
                 /\ toS' = IF alive[e] THEN [toS EXCEPT ![e] = Append(@, f.n)] ELSE toS
            ELSE UNCHANGED <<lastAckSent, toS>>
  /\ UNCHANGED <<sSt, sEp, next, lastAcked, unacked, alive, toR, rSt, received,
                 rWhy, sWhy, lostOne, answer, sync, sent, acked, reported>>

\* R's heartbeat says how far it has handled (Casts.heartbeat/1), due or
\* not. AckOnReceipt is the broken receiver that says how far it received.
\* At most one with the same count in flight, as for SBeat.
AckPoint(e) == IF AckOnReceipt THEN received[e] ELSE handledSeq[e]

RBeat(e) ==
  /\ Beats
  /\ rSt[e] = "up" /\ alive[e]
  /\ ~(toS[e] # <<>> /\ toS[e][Len(toS[e])] = AckPoint(e))
  /\ lastAckSent' = [lastAckSent EXCEPT ![e] = AckPoint(e)]
  /\ toS' = [toS EXCEPT ![e] = Append(@, AckPoint(e))]
  /\ UNCHANGED <<sSt, sEp, next, lastAcked, unacked, alive, toR, rSt, received, inbox,
                 handledSeq, rWhy, sWhy, lostOne, answer, sync>>
  /\ UNCHANGED hist

-----------------------------------------------------------------------------

Next ==
  \/ Connect \/ CastDown \/ SBeat \/ SAckOk \/ SAckBad
  \/ \E sz \in Sizes : CastTooBig(sz)
  \/ \E sz \in Sizes : CastBusy(sz)
  \/ \E sz \in Sizes : CastSend(sz)
  \/ SNotice \/ SStop \/ SyncCall \/ SyncDone
  \/ \E e \in Epochs :
       \/ Drop(e) \/ LoseFrame(e) \/ RNotice(e) \/ RStop(e)
       \/ RTake(e) \/ RGap(e) \/ ROverloaded(e) \/ RBeatOk(e) \/ RBeatGap(e)
       \/ RHandle(e) \/ RBeat(e)

\* Weak fairness for both sides' own steps, the handler, and a drop being
\* noticed. None for the network, a side stopping, the caller, or
\* heartbeats (the acknowledgement policy alone must drain the window).
Fairness ==
  /\ WF_vars(SAck) /\ WF_vars(SNotice) /\ WF_vars(SyncDone)
  /\ \A e \in Epochs :
       WF_vars(RCast(e)) /\ WF_vars(RHandle(e)) /\ WF_vars(RNotice(e))

Spec == Init /\ [][Next]_vars /\ Fairness

\* With the sender's heartbeat fair too: a lost last cast is found.
SpecBeats == Spec /\ WF_vars(SBeat)

-----------------------------------------------------------------------------
(* Properties *)

Reported   == UNION {Range(reported[e]) : e \in Epochs}
HandledSet == UNION {Range(handled[e]) : e \in Epochs}
SentSet    == UNION {Range(sent[e]) : e \in Epochs}
EpochOf(c) == CHOOSE e \in Epochs : c \in Range(sent[e])
Ended(e)   == e < sEp \/ (e = sEp /\ sSt = "down")

TypeOK ==
  /\ sSt \in {"down", "up"} /\ sEp \in 0..MaxEpoch
  /\ answer \in [Casts -> {"none", "ok", "busy", "toobig", "disconnected"}]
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

\* A5: busy, toobig and disconnected mean never sent, so never handled.
A5 == \A c \in Casts :
        answer[c] \in {"busy", "toobig", "disconnected"} => c \notin SentSet \cup HandledSet

\* A6: the window bounds both sides, in casts and in bytes.
InboxBound == \A e \in Epochs : Len(inbox[e]) <= W /\ Bytes(inbox[e]) <= WB
A6 == Len(unacked) <= SW /\ Bytes(unacked) <= SB /\ InboxBound

\* A9: S never holds more than its own limits, whatever R announced.
OwnLimits == Len(unacked) <= OwnW /\ Bytes(unacked) <= OwnWB

\* L5, its first half: an honest sender is never closed as overloaded,
\* however big its casts. (CastsIgnoreBytes: a sender that keeps to the
\* count alone is.)
NeverOverloaded == \A e \in Epochs : rWhy[e] # "overloaded"

\* An honest sender on an in-order link never meets gap, overloaded or hostile.
Clean ==
  /\ \A e \in Epochs : rWhy[e] # "overloaded" /\ sWhy[e] # "hostile"
  /\ ~LoseOne => \A e \in Epochs : rWhy[e] # "gap"

\* Witness (must fail with LoseOne): the gap is in fact detected.
NoGap == \A e \in Epochs : rWhy[e] # "gap"

\* A8: sync ok means every cast before it on that connection was handled.
A8 == sync.st = "ok" => \A i \in 1..sync.upto : sent[sync.ep][i] \in HandledSet

SyncLive == sync.st = "waiting" ~> sync.st # "waiting"

\* A full window always drains (or the connection ends, which empties it),
\* in casts and in bytes.
Drain == Len(unacked) >= SW ~> Len(unacked) < SW
DrainBytes == Bytes(unacked) >= SB ~> Bytes(unacked) < SB

\* With the connection staying up: every ok cast is acked.
AllAcked == \A c \in Casts : answer[c] = "ok" ~> c \in acked

=============================================================================
