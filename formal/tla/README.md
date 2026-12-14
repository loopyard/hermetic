# A model of a peer's calls across reconnects

Peer.tla models the call lifecycle of `Hermetic.Peer` (lib/hermetic/peer.ex) and of `Hermetic.call/3` (lib/hermetic.ex). It is the start of promise P1 in docs/spec.md. Run `./run.sh` (or `./run.sh Casts` for only the Casts checks); it fetches tla2tools.jar into formal/.tools/ if it is missing and runs every check below.

There is one client peer, which lives across connections, and one server peer per connection, which the listener starts for that connection and which ends with it. Each connection is an epoch with a FIFO queue each way. The network can drop a connection at any moment: bytes already written may still be read until the reader notices, and bytes written after are lost. Either peer can also go down on its own (silence, a failed send, `:replaced`). Callers call with a deadline or with `:infinity`. A peer that is not up answers `:disconnected`; a request that waited past its deadline is answered `:timeout` and not sent; otherwise it takes the next ref, sends the call and keeps it in `pending`. The answering peer starts a handler if fewer than `max_calls` are running, else answers `:busy`. A handler returns (a reply or a rescued raise) or dies, and the peer handles its `{:answer, ...}` and `{:DOWN, ...}` messages in that order. On `down/2` a peer answers every pending call `:interrupted`, and kills and forgets its running handlers. Timers fire after the deadline, and a caller may also give up on its own `GenServer.call` timeout.

The constant `AskerIsClient` picks the direction. When the client asks, refs never repeat. When the server asks, each new server peer numbers its calls from 0 again, so that is the direction where an answer from a handler that outlived its connection could match a different call.

Abstracted away: the handshake (a connection is either up or not), heartbeats and pings, casts and the inbox, the contract (`:not_shared`, `{:invalid, _}`, `:refused`, `:no_route`, `:bad_reply` are left out; they are decided before sending or have the same shape as `:busy`), the reaper's `:reap`, a client peer that stops or is told `:replaced` (as good as never reconnecting), and real time (a deadline is a flag that can turn true at any moment after the call).

Properties. ExactlyOnce says the peer replies to a call at most once, and C1 (temporal) says every call made is eventually answered and settled by the peer itself, under weak fairness of the peers' own steps, handlers ending, time passing and the runtime's monitors, with no fairness for the network or for callers giving up; together they stand for C1. C2 says every answer a caller gets was produced for that caller's own call. C3 says an answer of `:disconnected` or the pre-send `:timeout` means the call was never sent and no handler started, a `:busy` means no handler started, and a call whose handler started is answered only with a reply, `:raised`, `:timeout` or `:interrupted`. F4 says a peer that is not up holds nothing pending, and everything pending was sent on the connection it is on now. MaxCallsInv says no peer has more than `max_calls` in `running` or more than `max_calls` live handlers (L2).

Results, with 2 calls (one finite, one `:infinity`), 3 epochs and `max_calls` 1, TLC 2.19 on 10 cores:

Peer.cfg (client asks): no error; 4,177,797 states generated, 1,060,536 distinct, depth 33, 2 min 38 s.

PeerServerAsks.cfg (server asks): no error; 6,035,251 states generated, 1,377,044 distinct, depth 33, 3 min 34 s.

PeerBroken.cfg is the historical bug: `down/2` neither killed nor forgot `running` (`ForgetOnDown = FALSE`), server asks, 2 calls, 2 epochs. TLC finds C2 violated within seconds, with a 14-state trace (with several workers the exact state count at the stop varies by run): server peer 1 calls c1 with ref 0, the connection drops, the client's handler for c1 survives, server peer 2 calls c2 with ref 0, and the client sends c1's reply on the new connection, where server peer 2 gives it to c2. The same bug with the client asking does not break C2, because the client's refs never repeat.

PeerC3Red.cfg checks C3 as docs/spec.md wants it (`:timeout` and `:interrupted` only for a call that left) and fails as expected within a second, with a 4-state trace: a caller that gives up while its request is still in the peer's mailbox gets `:timeout` for a call that never left. That is the red half of C3.

Three calls with three epochs did not finish in ten minutes and was not checked.

# A model of acknowledged casts, before they are built

Casts.tla checks the design of promise L5 in docs/spec.md before any of it exists, so the design can be checked first. It follows Liskov and Shrira's call-streams, with AMQP 1.0-style credit. It models one direction: a sender that lives across connections, and one receiver per connection. Each connection numbers its casts from 1. The receiver puts them in an inbox, which a separate handler works through one at a time. Now and then it sends a cumulative acknowledgement of the highest cast it has handled. The sender keeps every cast that has not been acknowledged. Once it holds W of them, `cast` answers busy. When a connection ends, the sender reports what it still holds, in order, as unacknowledged for that connection. Nothing is resent. A `sync` answers ok once every cast made before it on the connection has been acknowledged, or interrupted if the connection ends first. Connections can drop at any moment, and either side can stop.

The model checks A1 to A8. A1 says every cast answered ok ends up either acknowledged or reported, never both and never neither. It is checked as an invariant, and also as a liveness property under fairness for both sides' own steps. A2 says an acknowledgement never gets ahead of the handler. A4 says a connection handles a prefix of what was sent, in order and without duplicates, and nothing is handled twice across connections. A5 says busy and disconnected mean the cast was never sent. A6 says the window bounds both the unacknowledged list and the inbox. A8 says a sync that answered ok means every earlier cast was handled. With the connection kept up (CastsUp.cfg), every cast answered ok is acknowledged and a full window always drains.

Results, with 3 casts, W = 2 and 2 connections, TLC 2.19 on 10 cores:

Casts.cfg (the design): no error; 1,344,453 states generated, 343,000 distinct, depth 25, under a minute.

Casts3.cfg (the same over 3 connections, invariants only, since liveness at this size did not finish in ten minutes): no error; 33,428,813 states generated, 7,243,064 distinct, depth 30, 1 min 20 s.

CastsUp.cfg (the connection stays up, 1 connection): no error; 1,229 states generated, 542 distinct, depth 17, under a second.

CastsGap.cfg lets the network lose one cast frame, which cannot happen over TCP. A1, A4 and the rest still hold, so the receiver closes with `gap` before it handles anything past the hole. CastsGapSeen.cfg is the witness that it does close (NoGap is violated, 6 states). Result: no error; 1,865,266 states generated, 469,392 distinct, depth 25, 13 s.

CastsGreedy.cfg has a sender that ignores the window. The receiver closes with `overloaded` instead of queueing past W, and A1, A2, A4, A5 and A8 still hold. Result: no error; 1,416,808 states generated, 357,929 distinct, depth 25, 10 s.

CastsA3Red.cfg asks for "reported unacknowledged implies not handled", and TLC breaks it in 6 states. A cast is sent, then the sender stops and reports it. The receiver still reads it from the socket buffer and handles it. Not acknowledged is not the same as not handled.

CastsAckOnReceipt.cfg is a broken receiver that acknowledges casts on arrival. TLC breaks A2 in 6 states: a cast is received, acknowledged and counted as acknowledged by the sender before anything handles it.

One thing the model shows that the design does not cover: if the frame lost under the CastsGap switch is the last one sent, nothing follows to expose the gap. A1's liveness then fails, and that cast, along with any sync waiting on it, stays pending until the connection ends. TCP makes this impossible, but if heartbeats carried the sender's `next` the receiver could still detect it.
