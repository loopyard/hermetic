# What Hermetic promises

Hermetic carries messages over a connection that will break. It doesn't hide that. Every promise below is about what you can know when it does, and each names the test that holds Hermetic to it. A promise with no test is marked **red**: it's the next thing to make true, test first.

When code and this page disagree, one of them is wrong, and a test decides which.

## Every call ends, in a way you can act on

**C1. A call always ends.** It gets an answer, or an error, within its timeout plus a second. Never an exit, never a hang. *(hermetic_test "a call not answered in time…", lifecycle_test "…:infinity…", "a negative timeout…")*

**C2. An answer is to its own call.** A reply never reaches any caller but the one that asked, across timeouts, reconnects and restarts. *(lifecycle_test "an answer from a handler started on the old connection…", faults_test "a stall longer than a call's timeout…")*

**C3. A caller can tell "it didn't happen" from "it might have".** A call that never left this side is `{:error, :disconnected}`, `:not_shared` or `{:invalid, _}`, and can be asked again safely. One that was sent and then lost is `{:error, :interrupted}` or `{:error, :timeout}`: it may have run. A call still waiting its turn in the peer when its caller's time is up is never sent. An answer lost on the way back can't be told from a call lost on the way out, by anyone, so "it might have" is as much as can be said; a call that must not run twice carries its own id for the other side to recognise. *(audit_test "C3…", `formal/tla`)*

**C4. A handler that fails is an error to its caller, at once.** Raising, exiting, being killed by a linked process, or answering outside the contract. *(hermetic_test "a handler that raises…", lifecycle_test "a call whose handler is killed…")*

## Nothing outside the contract crosses

**S1. Only what the contract describes is sent or acted on.** A message, reply or hello that doesn't fit is refused before any handler sees it, on both sides. *(hermetic_test "what this side would send…", "a call the contract does not allow…", hardening_test hellos, codec_test properties)*

**S2. The wire makes no atoms, runs no code, and can't make memory or CPU balloon.** No new atoms, no functions, pids or refs as data, no compressed frames, nothing over `max_frame` (`max_hello` before the handshake), no integer past 64 bits unless the contract says so, and nothing from an unproven peer decoded at all: the handshake's frames are read as bytes until the other side has proven itself. *(codec_test, hardening_test "a compressed…", fuzz_test, security_test, round2_protocol_test "decoded before proof")*

**S3. No one without the secret gets past the handshake, and a server that can't prove it is never told anything that matters.** It hears the contract's name, a fingerprint and a nonce, and never the client's hello or shape; can't make either side decode anything, can't swap a fingerprint, and over TLS can't use a handshake it relays. *(hardening_test "a shared secret", security_test)* A model of the handshake is checked by Tamarin (`formal/handshake`): without the secret no welcome, proof or ready is accepted, none can be replayed or reflected, no fingerprint or shape swapped, and over TLS a relay with two sessions completes neither. It found what the tests had not: being told "replaced" stops a client for good, and could be said by anyone on a plain TCP path, at the handshake or after it. Both are now under the server's proof *(audit_test "S3…")*.

**S4. Nothing a stranger sends stops the listener serving others,** except by holding connections open. Garbage at any step, port scans and bursts are turned away. Idle connections are not: up to `max_handshakes` (100) connections that have proven nothing yet are held at once, and each until `handshake_timeout` (10 s, the TLS handshake, hello, proof and `authenticate:` all told) closes it; one past the limit is closed as it is accepted. So enough of them, held open, keep every new client out, though not those already connected. Limiting connections per address belongs in front of the listener. *(fuzz_test, listener_test, round2_docs_test "S4…")*

**S5. Nothing crosses a network unencrypted by accident.** Plain TCP is loopback unless the network is said to encrypt it; between machines, TLS 1.3; between programs on one machine, a Unix socket only its owner can reach. Where a listener binds is said with `ip:` only, never in `socket:`, so the rule sees it. *(local_test, round2_docs_test "S5…", round2_protocol_test "over TLS 1.2")*

**S6. Every shape has a bound.** Maps keyed by data (`map_of`), tuples and plain data (`:plain`, as JSON has it) are each limited in items and depth, and plain data holds no atoms, tuples, pids or invalid text. *(types_test)*

**S7. A connection is built up a layer at a time, and upgraded by building it again.** **Red.** Today a connection speaks one contract. The handshake settles a base contract; on it, either side asks to open a channel with a named contract (`ports`, `files`), and the two speak what both describe alike, or refuse. A channel's contract is fixed until it closes, so no contract changes under a message already sent. To upgrade, close and open again, or reconnect. Channels are for negotiating what a connection speaks, not for flow control. Both sides must have a contract compiled in to check it: a channel picks among contracts, it never loads one.

**S8. Peers speak what their contracts share, and nothing else.** A contract is its name, pins and shape. The same fingerprint is the same contract, and the handshake carries nothing more. When shapes differ, each side's shape goes only to a side that has proven itself (with a `secret:`; without one, to anyone who connects), and both speak only the messages the two describe exactly alike. Sending one that isn't shared is `{:error, :not_shared}`, before anything is sent; receiving one is refused. Different names, different pins or nothing in common refuse the connection. *(hermetic_test "shapes", security_test "can't swap the client's fingerprint")*

## Failure is noticed, and told

**F1. A connection that stops working is declared down within `dead_after` plus one `heartbeat`.** Silence is checked on each heartbeat, so with the defaults, down comes 45 to 60 s after the last thing heard. Whether the other side goes silent, stops reading, or the network drops it. *(hermetic_test "a server that goes silent…", faults_test "a link that goes silent…", lifecycle_test "a peer whose writes block…")*

**F2. Every watcher hears every change, including the peer itself ending.** A peer killed outright (`Process.exit(pid, :kill)`, a supervisor's `:brutal_kill`) runs no code on the way out, so it can't tell anyone: a watcher that must know also holds a `Process.monitor/1` on it. *(hardening_test "monitor tells how it is now…", lifecycle_test "watchers are told :down…", round2_docs_test "F2…")*

**F3. A client comes back by itself,** waiting longer each time, until it's replaced. *(hermetic_test "a client reconnects by itself…", faults_test)*

**F4. Calls waiting when a connection ends are answered at once, not at their timeout.** *(hermetic_test "calls waiting when the connection drops…")*

## Under load, it degrades on purpose

**L1. Casts arrive in order, one at a time, with none skipped.** Each is numbered on its connection; a number out of turn is a gap and ends the connection, so nothing is handled past a hole, and a heartbeat says how many were sent, so a hole at the very end shows too. A sender that ignores the window it was given is closed rather than filling memory. *(hermetic_test "casts arrive in the order…", casts_test "what a real peer never says", `formal/tla/Casts.tla` A4, A7)*

**L2. At most `max_calls` run at once; past that, `:busy`.** *(hermetic_test "past max_calls…")*

**L6. A broadcast is held up by no one.** Peers are told side by side, so one too busy to take a cast delays no other. *(audit_test "broadcast")*

**L3. A listener serves a hundred clients connecting at once.** *(listener_test "a burst")* **Red:** a soak with thousands of connections, held open, with slow readers and cast floods, checking memory per connection stays bounded and honest calls keep their latency.

**L4. Nothing is left behind.** A connection that ends leaves no process, no registration and no socket: handlers still answering its calls are stopped, since their answers have nowhere to go, and a client that reconnected while they ran could otherwise start `max_calls` more each time. That holds for a peer killed outright, a handler that traps exits, and a connection replaced while it is stuck in a send. A handler whose work must not stop halfway hands it to a process of its own. *(fuzz_test, lifecycle_test "stopping a peer normally…", round2_docs_test "L4…")*

**L5. A sender is told it's ahead before anything is lost, and after a drop it knows which casts weren't acknowledged.** The receiver acknowledges each cast once its handler has run (`sync/2` waits for that). A sender with a whole window unacknowledged, the receiver's `max_casts`, is told `{:error, :busy}` and sends nothing. When a connection ends, every cast sent on it and not acknowledged is given to whoever watches the peer, oldest first, before `:down`. An old design: Liskov and Shrira's call-streams (1988), with a window as AMQP 1.0 grants credit. Not acknowledged is not the same as not handled: the acknowledgement itself can be what was lost, as with C3, so what is given back may have been handled and what was acknowledged was. Nothing is resent; that is for the application, which knows whether twice is harmless. The rules are data (`Hermetic.Casts`), modelled before they were written and checked by TLC in every order a connection can drop, with acknowledging on receipt kept as a control that must fail. *(casts_test, casts_rules_test, `formal/tla/Casts.tla`)* **Red:** resent automatically and de-duplicated across connections (acknowledged streams); that needs an identity for a sender that outlives its connection.

## Proven, not only tested

**P1. The peer's life across reconnects is modelled and checked.** A TLA+ model of two peers and a connection that drops (`formal/tla`), checked by TLC for C1, C2, C3, F4 and L2 under every interleaving of two calls over three connections, whichever side asks. With the handlers left running across a drop, as they once were, it finds C2's bug in fourteen steps. C3 holds one way only: an answer that says "never left" is never wrong, while one that says "it may have" is sometimes said of a call that didn't (a write that failed, a peer that ended with the request still waiting), which errs on the safe side. Not modelled yet: casts, heartbeats, `:replaced`, more than one handler at once.

**P2. The races in the small pieces are explored exhaustively.** The listener's rules (who holds an id, who was replaced, when that is forgotten) are data (`Hermetic.Listener.Registry`), held to five properties over random runs *(registry_test)*; the casts' rules likewise *(casts_rules_test)*. **Red:** the reaper and the listener's processes around those rules, in every order (Lynx's `server_law` or Concuerror).

**P3. Types.** Every public function has a spec, and Dialyzer and Elixir's type checker hold them in CI.

**P4. The seal's laws are proven of the code itself.** Lean, through Lynx, checks laws over every input (`laws/`): the seal never raises, whatever it is given; what it passes is within its bound; plain data holds no atoms, tuples, pids or functions and is at most 16 deep; the handshake's frame reader never raises on bytes. And no two terms share canonical bytes, maps included, so no two contracts share a fingerprint but by a hash colliding, and no two handshakes a transcript: Lean first found that false past 4 GB, which is now refused, and then proved it. **Red:** the frame reader's atom fields, which need a function Lynx does not model yet.
