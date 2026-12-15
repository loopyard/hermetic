# TLA+ models, and what ties them to the code

Two models, checked by TLC (`./run.sh`; `./run.sh Casts` for one). `run.sh` fetches TLC v1.7.4 into formal/.tools/, checks its SHA-256 (`tools.sh`), and runs every config below. Each config must pass, or (a control) must break the property it names. Each passing config also runs with coverage, and must fire exactly the actions expected of it: an action that never fires where it should, from a guard typo say, fails the run.

A model that the code can drift away from without anything failing proves little. So `./traces.sh` has TLC simulate each model and writes the traces to `traces/` as JSON (a fixed seed, one worker: the same bytes each time). Tests replay every trace through the pure modules the model describes, step by step. Each action calls the function it stands for, and the code must answer as the model did: busy, gap, overloaded, nothing waiting. After each step, an abstraction of the module's data must equal the model's next state. Each trace file records the SHA-256 of the model files it was made from, so stale traces fail `mix test`. `conformance_mutants_test.exs` keeps copies of the code with one off-by-one each, and every copy must be caught. CI also regenerates the committed traces and fails if they differ, and replays a fresh, larger set made with another seed.

## Casts.tla: acknowledged casts, tied to `Hermetic.Casts`

One direction of casts on one connection after another. A sender lives across connections, and each connection has its own receiver. Casts are numbered from 1 on each connection. Each cast has a size (its frame's bytes, from `Sizes`), and the window is in casts and in bytes: the receiver announces `{W, WB}`, and the sender keeps to the smaller of that and its own limits (`OwnW`, `OwnWB`), says busy at either and toobig for a cast bigger than its whole byte window. The receiver takes only the next number: anything else is a gap, and more than the window unhandled, by count or bytes, is overloaded. Either one closes the connection. A handler works through the inbox. An acknowledgement goes out once it is due (`due/1`: everything received handled, or half a window since the last one) and on every heartbeat. The sender's heartbeat says how many casts it has sent (`check/2`), so a lost last cast shows up as a gap too. When a connection ends, the sender hands back what was never acknowledged, in order. Each action is one function of `lib/hermetic/casts.ex`, or one outcome of it.

Tied by `test/conformance_casts_test.exs`, which replays `traces/CastsTrace*.json` (the design, a connection that stays up, a sender that ignores the window, a network that loses a frame, and own limits smaller than the other side's). The mapping and the abstraction are in `test/support/conformance_casts.ex`.

Checked: A1 says a cast answered ok is acknowledged or handed back, never both, and A1Live says it eventually is. A2 says an acknowledgement never gets ahead of the handler. A4 says a connection handles a prefix of what was sent, in order, and nothing twice. A5 says busy and disconnected mean never sent. A6 says the window, count and bytes, bounds both sides. OwnLimits says a sender never holds more than its own limits, NeverOverloaded that an honest sender is never closed as overloaded, and DrainBytes that a full byte window drains. A8 says a sync that answered ok means every earlier cast was handled. The configs: Casts (the design, with liveness), Casts3 (three connections, safety only, no heartbeats, to stay small), CastsUp (the connection stays up: everything is acknowledged), CastsGap and CastsGapLive (one frame lost, the last one included: the receiver closes with a gap, and with a fair heartbeat every cast is still settled), CastsGreedy (overloaded, never queued past the window), and CastsOwn (the other side announces more than this side's own limits, and a cast can be bigger than the whole byte window). The controls must fail: CastsGapSeen (gaps are in fact found), CastsGapNoBeat (without heartbeats, a lost last cast is never found), CastsA3Red (a cast handed back may still have been handled), CastsAckOnReceipt (acknowledging on arrival breaks A2), and CastsIgnoreBytes (a sender that keeps to the count and not the bytes is closed as overloaded: NeverOverloaded breaks). The mutants include one that forgets to subtract a cast's bytes when it is acknowledged, and one whose receiver checks its bytes without the arriving cast's size; both are caught.

Not covered: the contract, the writer and its send queue (`Hermetic.Outbox`), and the peer process around these rules. The bad-ack path is in the model, but the model's receiver never sends one, so no trace takes it.

## Peer.tla: calls across reconnects, tied to `Hermetic.Peer.Core` and `Hermetic.Calls`

There is one client peer that lives across connections, and one server peer per connection. Calls can go either way, and handlers run on the answering side under `max_calls`. The model also has deadlines, callers that give up or exit, and a network that can drop a connection at any moment. It checks that a call is answered at most once (ExactlyOnce) and eventually (C1), with its own answer (C2). C3 says "never left" is never wrong. F4 says nothing is pending on a peer that is down. MaxCallsInv says `max_calls` bounds running handlers. A caller that times out or exits sends `{:cancel, ref}`, and the answering side stops that handler (DeliverCancel); a handler can also be stopped at its deadline (HandlerDeadline: its caller's, said nothing, or `call_timeout:`, answered `:timeout`). CancelOwn says a cancel is sent only for a call whose caller has stopped waiting, and can only stop that call's handler. These are on with `Stops = TRUE`: PeerStops (client asks) and PeerStopsServer (server asks, where refs restart on each connection), two connections each, to stay small; Peer, PeerServerAsks and PeerCalls keep `Stops = FALSE` and up to three connections. The control PeerStopsBroken (handlers kept across a drop, as once) breaks CancelOwn: a cancel for a new call stops an old call's handler under the same number. CallsInv and RefsNeverReused say the call table stays within `max_waiting:` and that refs are never reused. The configs are Peer (client asks), PeerServerAsks, and PeerCalls (a full table, callers that exit). The controls must fail: PeerBroken is the old bug, where `down/2` kept running handlers and an answer matched another call (C2 breaks). PeerC3Red is C3 as docs/spec.md wants it: a caller that gives up before its call leaves gets `:timeout`.

**Tied, the call tables:** each peer process's call table (`nextRef`, `pending`) is touched only through the `Calls*` operators, one per function of `lib/hermetic/calls.ex`: `next`, `asked`, `answered`, `gone`, `ended`. `test/conformance_calls_test.exs` replays `traces/PeerTrace*.json` (client asks, server asks) through `Hermetic.Calls`. See `test/support/conformance_calls.ex`.

**Tied, the peers:** what a peer decides is `Hermetic.Peer.Core.handle(core, event)`, a pure function that gives back the connection and a list of effects (`lib/hermetic/peer/core.ex`); `Hermetic.Peer`, the process, turns each message into an event and does what the effects say. `test/conformance_core_test.exs` replays the same traces through it, with one core for the client and one for each server peer. See `test/support/conformance_core.ex`.

Each action of the model that a peer decides is one event, or a few:

| Peer.tla | Events for the core |
|---|---|
| Connect | the client's `:connect` (when it had lost a connection); for the new server peer `:start`, `{:accepted, _}`, `{:handshaken, {:ok, _}}`, `{:armed, _}` |
| ClientUp | `{:connected, _}`, `{:armed, _}` |
| Down, Notice | `{:link_down, :closed}` |
| Stop | `:stop`, then `{:terminate, :normal}` |
| RequestDown, RequestLate, RequestBusy, RequestSend | `{:request, from, {:call, message, by}, now}` |
| Timeout | `{:call_timeout, ref}` |
| CallerGone | `{:gone, {:call, ref}}` |
| DeliverRun, DeliverBusy, DeliverAnswer, DeliverLate, DeliverCancel | `{:data, bytes, now}`: the frame the other core sent |
| HandlerDeadline | `{:handler_timeout, handler}` |
| HandleAnswer | `{:answer, handler, frame, complaint}` |
| HandleDown | `{:handler_down, handler}` |

After every step the code must have done what the model did. Every frame a core sent (`{:send, envelope, _}`) is on the model's connection, in order, and nothing else is (`net`): the same kind, under the same number, for the same reason. Every caller a core answered (`{:reply, from, _}`) is one the model answered in that step, with the same answer, made for the same call (`peerAns`). And the abstraction of each core equals the model's state:

| Peer.tla | `Hermetic.Peer.Core` |
|---|---|
| `st[p]` | `status` and `phase/1`: up, down (a client dialing or waiting to; a server about to stop), gone (stopped) |
| `nextRef[p]`, `pending[p]` | `calls.next`, and `calls.waiting` as ref and caller |
| `running[p]`, `hRef` | `running.handlers`: each handler's call, and the number it runs under |

The network (Drop, `alive`, `net`), the callers (Issue, Expire, GiveUp, CallerExit, CallerDie) and the handlers' own ends (HandlerFinish, HandlerDie) stay in the replay, as its environment: they change only what later events say. Two things the replay settles that the model leaves open. Whether a handler stopped at its deadline was stopped at this side's (`own`) is chosen by the model when it happens, and by the code when the call is made (from the time the caller has left against `call_timeout:`), so the replay reads ahead and gives the call a deadline to match. And "dialing" (the dial has succeeded, the client has not heard) is the replay's to know, not the core's: to the core it is still connecting.

`conformance_mutants_test.exs` holds four broken cores, and each is caught: one that tells a waiting caller nothing when its connection ends, one that takes a call while there is no connection, one that keeps its handlers across a drop (PeerBroken, in code), and one that sends a handler's answer after its call was cancelled.

**Not checked against the code:** the process around the core, `lib/hermetic/peer.ex`: that each message becomes the right event and each effect is carried out. Tests with real sockets cover that; no model does. What the core decides outside this model (casts, heartbeats, the send queue, replaced, an orderly stop with its grace) is held by `test/peer_core_test.exs`, event by event, and by `test/peer_core_property_test.exs`, which gives the core any sequence of events a peer could and checks its books after each.

Abstracted away in the model: the handshake, heartbeats and pings, casts, the writer (a frame sent is on the connection at once), the contract (`:not_shared`, `{:invalid, _}`, `:refused`, `:no_route`, `:bad_reply`), the reaper's `:reap`, a client told `:replaced`, and real time (a deadline is a flag that can turn true at any moment after the call).

Results from TLC 2.19 (v1.7.4) on 10 cores are printed by `run.sh`. The logs are in formal/.tools/states/.
