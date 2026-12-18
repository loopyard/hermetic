# Changelog

## Unreleased

Everything since commit `07da4c6`, the handshake revision 2 that Loopyard pinned. Moving an application across it is in [upgrading](https://github.com/loopyard/tether/blob/main/docs/upgrading.md).

### Erlang API and Registry restarts

- Erlang clients can use `tether:call/3`, `tether:cast/3`, `tether:sync/2`, `tether:watch/1` and `tether:unwatch/1`. Handlers use `-behaviour(tether).`. [Example supervisor](https://github.com/loopyard/tether/blob/main/examples/tether_ping.erl).
- Calls to a client named through a stopped Elixir Registry return `{:error, :disconnected}`. A watch follows the client when the Registry and client restart.
- These changes leave the wire protocol unchanged.

### Renamed from Hermetic to Tether (no wire change)

The library was called Hermetic until its first Hex release, and is now Tether: the Hex package and OTP application `:tether`, every module `Tether.*`, the messages a watcher gets `{:tether, ref, event}`, telemetry events `[:tether, ...]`, its registered names (`Tether.Supervisor`, `Tether.Listening`, `Tether.Listeners`, `Tether.Watchers`, `Tether.Memory`, `Tether.Local`) and log lines starting `tether: `. The repository moves to `loopyard/tether`.

The wire keeps the old name, so a Tether build and a Hermetic build of the same revision talk to each other and either side can be deployed first. Three constants stay as they were: the prefix `"hermetic "` of every proof's label, the TLS exporter label `EXPERIMENTAL-hermetic`, and the name `hermetic` in the certificate a listener with no identity makes for itself. `test/wire_name_test.exs` pins them; changing one would be a wire change. The handshake's golden vectors (`formal/handshake/vectors.json`) are unchanged.

Moving an application is a find and replace, in [upgrading](https://github.com/loopyard/tether/blob/main/docs/upgrading.md#renamed-from-hermetic-to-tether-no-wire-change).

### Big messages go in parts, and hold up nothing behind them (wire change, still revision 5)

One big frame held up every frame behind it on its connection (#47): a 1 KB call behind a 6 MB cast on a 500 KB/s link waited twelve seconds and was told `:timeout` though it had never left, and pings, acknowledgements and cancels waited with it. Revision 5 is not deployed anywhere, so it changes in place; both ends move together. A build from before this change closes a connection that sends it a message in parts (`:not_an_envelope`); one with it takes whole messages of any size.

- A call's message, a cast's message or a reply of more than 64 KB goes in parts: its frame carries the message's length where the bytes were, and the bytes follow in `{:part, bytes}` frames of 64 KB. The writer sends frames handed to it meanwhile between two parts, so a small frame waits behind at most one part of a big message. Everything but the parts is still written and read in the order made: a call or cast in parts takes its number, its slot and its bytes against `max_call_bytes:` or the cast window when its frame comes, and is run or handed on once whole, a later cast waiting for it; a reply in parts goes to its caller once whole. Messages in parts go one after another, at most 64 under way each way. `max_frame_bytes:` bounds a message in parts as a whole, and a receiver holds one message in parts at a time as it comes in. A small call behind a 6 MB cast on a 500 KB/s link now answers in about 0.2 s (`slow_link_test`); on `main` it timed out at 4 s.
- The writer drops a call whose caller stopped waiting before its turn to be written came: it never left, and the other side never runs it.
- Why parts and not a second connection for bulk: one connection keeps one order, one window and one liveness check, and a second would need its own handshake, registry key and replacement rules. Parts change only the writer and what the core does with a message that is not yet whole.
- The TLA+ models are unchanged: the frames they model (calls, cancels, replies, casts, acknowledgements, heartbeats) are still written and read in the order made, and a message in parts is, to them, one whose frame came and whose handler or inbox has not yet got to it. The simulation sends calls, casts and replies in parts, with frames between the parts.
### A listener holds its clients' calls and casts to one budget (no wire change)

The frames, the handshake and the revision are unchanged (#48). A peer with these changes talks to one without them.

- `max_listener_bytes:` (1 GB, or `max_call_bytes` + `max_cast_bytes` if that is more) bounds the bytes of their clients' calls being handled and casts not yet handled that all of a listener's connections hold together. A call past it is answered `:busy` (`{:remote, :busy}` to its caller, a `[:tether, :busy]` event with `limit: :max_listener_bytes`); a connection whose cast would go past it is closed as `:overloaded`, and its client given its casts back. `Tether.listener_info/1` says `held_bytes:` and `max_listener_bytes:`. What a peer held is given back however it ends, killed outright included.
- A frame over 64 KB that is not a tuple of atoms, integers and binaries is refused as `:not_an_envelope` before it is decoded. Every big envelope is one; a 6 MB list of empty lists took the connection's process to 225 MB before it was refused.
- Messages are still decoded without a heap limit, in the handler's task, the inbox or the caller: a frame decodes to at most 16 times its bytes, and a charlist gets to the same 16 times, so a limit that would stop a hostile message would stop a plain one of the same size. docs/operations.md has the arithmetic.

### Big messages cost their own process, not the connection's (no wire change)

The frames, the handshake and the revision are unchanged (#68, #69, #74). A peer with these changes talks to one without them.

- A connection's process no longer checks, encodes or decodes a message or a reply (#68). `Tether.call/3`, `cast/3` and `broadcast/2` check and encode the message in the caller (`broadcast/2` once for every peer), and hand the connection its bytes; a call's handler task decodes and checks its message and encodes its reply; the inbox decodes a cast; the caller decodes its reply. The connection frames bytes and holds every limit to the frame it makes: frame size, `max_call_bytes:`, the cast window by bytes and `max_send_queue_bytes:` are checked there before anything is sent. Echoing a 1 MB map over one connection went from 19-31 calls/s to 36-46 with 8 callers, and from 12-17 to 16-22 with one (TCP loopback, a loaded laptop).
- The writer sends small frames that wait behind one another in one write (#69): up to 64 frames of 16 KB or less, at most 64 KB in all. A big frame or a flush behind them is done in its turn, in order. Small casts from 50 callers went from 71-112k/s to 90-176k/s.
- The plain-data check (`plain?/2`) walks maps by their iterator and tuples by index, without building lists of them (#74), about twice as fast. Its Lean law now proves it ends on every term by induction on the term, with no call-depth bound.
- What can be seen: a message that is not plain data is `{:error, {:invalid, :not_plain}}` even when the peer is down (it was `:disconnected`); `[:tether, :call, :stop]` says `:ok` for every reply that came, and one its caller can't decode is then a `[:tether, :refused]` event with `what: :reply` and `reason: :undecodable`; a call that is not plain data, or can't be decoded, takes a handler's slot until its task finds so, so at `max_calls:` it is answered `{:remote, :busy}` rather than `:refused`; a cast that is refused is a `[:tether, :refused]` event when its turn in the inbox comes, not when it arrives.
### A replaced client stands by; `max_calls` is per connection (no wire change)

The bytes on the wire are unchanged, and so is the revision.

- A client told `:replaced` no longer stops dialing for good (#44). It waits, as after any drop, and dials again as the same run; the listener turns it away while the newer connection holds its id, and it comes up by itself once the id is free. Two machines with one id settle as one up and one waiting, and a rolling deploy's old release no longer needs a restart to recover if the new one goes. Why this and not an exit or first-wins: `docs/spec.md` F6.
- `max_calls:` is documented as a bound per connection (#66): a server peer killed outright has its handlers killed just after it, so a reconnect of the same id can briefly run its own beside them. The stress test now counts handlers per connection.

### Identity: a client names its server, and a server's certificate lasts 30 days (no wire change)

The frames, the handshake and its transcript are unchanged, and so is the revision (#50). A client with these changes reaches a listener without them, and the other way round, as long as the client names the server its certificate was issued to.

- A client with `identity:` must say `server:`, the name in the certificate of the server it means. A server certificate the same root issued to another name is refused in the TLS handshake, and the dial fails as `:wrong_server` (`Tether.info/1`'s `dial_error`). `server: :any` takes any server the root issued one to, as before. `server:` without `identity:`, or on a listener, raises.
- `Tether.Authority.issue/4` and `certify/5` give a server's certificate 30 days. A client's and a root's still don't expire unless asked. `days:` takes a number of days or `:never`; anything else raises `ArgumentError` (it was `FunctionClauseError`, and `days: nil` meant no expiry).
- `Tether.Authority.expires/1`: when a certificate stops being taken, or `:never`.
- A listener's `identity:` given as a function is called for every connection's TLS handshake, so a renewed server certificate is shown from the next connection on with no restart. `Tether.Transport`'s optional `handshake/2` callback is now `handshake/3`, given the options of the peer that will own the connection.
- Issued certificates carry subject and authority key identifiers; a root carries its subject key identifier.
- Proofs: the Tamarin identity mode has `identity_pinned_server` (a client that means S takes a welcome only from S unless S's key leaked), and a control, `tls-identity-nopin`, that must fail and does; the control is replayed against the code.

### A slow link stays up; a peer's processes are OTP's (no wire change)

The bytes on the wire are unchanged, and so is the revision.

- A big frame on a slow link that is moving no longer ends the connection (#42). Over TCP, TLS and `:local`, bytes of a frame still arriving count as heard for `dead_after_ms:`, and a frame is written 64 KB at a time, so `send_timeout:` is a limit on each 64 KB, and no write, a heartbeat's after a big frame included, waits on more than one slice to drain. After the handshake those links carry bytes as they come (`packet: :raw`) and the peer finds the frames itself; a frame over `max_frame_bytes:` still closes the connection with `:emsgsize`.
- `Tether.Transport` has a new optional callback, `stream/1`. A link without it carries whole frames, as before.
- A peer's helpers are a supervision tree (#35): a supervisor of the peer's own, linked to it, holding a `Task.Supervisor` (call handlers, the dial, the handshake) and, while a connection is up, a writer and an inbox that are GenServers. The reaper, the go messages before each helper ran, and the read of the inbox's process dictionary are gone. A crash in one of them is reported; a peer killed outright logs its supervisor's exit. A peer whose supervisor goes stops as `{:supervisor_down, reason}` (it was `{:reaper_down, reason}`).
- The inbox and the writer hibernate after `hibernate_after:` rather than whenever they run out of work, and collect at once after a big frame.
- Tests: a slow link (`Tether.Test.SlowLink`) that a 3 MB frame takes six seconds to cross with `dead_after_ms: 2_000`, and a slow reader that an 8 MB frame takes six seconds to reach with `send_timeout: 3_000`; each fails without its half of the change.
### Seeing connections, and bounds on memory

The wire did not change (#48, #49).

- `Tether.connections/2` gives every peer of a listener and what it holds, asking them all at once; `Tether.listener_info/1` what the listener holds; `Tether.info/1` says much more: phase, calls and casts held and their bytes, the cast window, bytes in and out, time up, round trip, connections had, why the last ended and why the last dial failed.
- `Tether.kick/1` closes one connection, which then comes back.
- Events: `[:tether, :connection, :stats]` each heartbeat, `[:tether, :busy]` at each limit, and a `:duration` on a connection that ended.
- `max_call_bytes:` bounds the bytes of the other side's calls being handled; `max_peers_per_address:` the peers one address may hold on a listener.
- A client's first wait before dialing again is spread, from the floor of `backoff_ms:` to twice it.
- TCP and TLS sockets are `nodelay: true`.
- A cast not yet acknowledged is kept as its frame only.
- The soak test's rise in memory was the test's own ledger and the peers' uncollected heaps; it now checks what the library holds once collected, before and after the chaos.
- Not done, as each needs the wire to change: a ping that echoes a time (the round trip here is measured from this side's ping to its pong), a trace id in the envelope, and a `going_away` frame for deploys. The byte budget across a listener came after (above).

### Handlers and versions: revision 5

The wire changed. A revision 4 client is refused `:handshake` by a revision 5 listener, and a revision 5 client `:not_a_hello` by a revision 4 listener; neither gets a call or cast through, and both ends move together. Revision 5 has not run in production. It is meant to be the last revision that needs both ends to move together.

- `Tether.Contract` and `Tether.Router` are deleted (#60). Each side gives `handler:`, a module with `handle_call(message, peer)`, `handle_cast(message, peer)` or both (`Tether.Handler`). A message no clause matches is answered `{:error, :not_understood}` (a call) or dropped (a cast), with a `[:tether, :refused]` event.
- `protocol:` and `versions:` replace `contract:` and its fingerprint (#43). The hello says the protocol's name and the versions the client speaks; the server picks the highest in common, or refuses `:no_common_version` or `:wrong_protocol`. The handshake's proofs cover the name, both lists and the pick. The version is `peer.version` in a handler and `version:` in `Tether.info/1`.
- Tether no longer checks a message's fields. It still bounds a frame, decodes safely, and lets only plain data through, at most 16 deep; a struct is not plain data. Types, sizes, reply shapes, hello fields and direction are for the handler's clauses to check. The whole list is in upgrading.
- Gone with the contract: `{:error, :not_shared}`, `{:error, :no_route}`, the field reasons of `{:invalid, _}` (only `:not_plain` and `:too_big` remain), fingerprints and their pin tests, generated types, `Tether.Codec.valid?/2`.
- The handshake's own revision is negotiated (#43). The hello says the revisions the client speaks, as `{:hello, revisions, protocol, versions, max_frame, nonce}`; the server picks the highest in common and says it, with its own list, in the welcome; the client checks the pick (`:wrong_revision`). Both lists and the pick are in what every proof covers. Only revision 5 is spoken today: the tests give the real client and server a second one to try it with.
- A client and a server with no revision in common say so. The server answers `{:refused, :handshake, revisions}` with its own list, the one frame every later revision keeps; the client's dial fails as `{:no_common_revision, theirs, hint}`, it keeps dialing, and it logs once, as a warning, which revisions each end speaks and which end to upgrade.
- A call's message, a reply and a cast's message each travel as bytes of their own inside the frame (#67): `{:call, ref, bytes, left}`, `{:reply, ref, bytes}`, `{:cast, seq, bytes}`. The envelope always decodes, so one that names an atom the receiving BEAM never loaded fails alone: a call is answered `{:error, :not_understood}`, a cast is dropped and acknowledged in its turn, a reply is `{:error, :reply_not_understood}` to its caller, each a `[:tether, :refused]` event with reason `:undecodable`, and the connection stays up. Before, each closed the connection as `:not_a_term`, and every call on it was `:interrupted`. The frame's cap, the 16 levels, plain data and the cast window's byte count are as before; a frame is 6 bytes longer per payload. A test runs two BEAMs (OTP's `:peer`, no distribution) whose code differs by such an atom, both ways (#71).
- A listener with no version in common says its own, `{:refused, :no_common_version, versions}`, and the client's dial fails as `{:no_common_version, theirs, hint}` (#72). A client refused for a reason no redial fixes (no revision or version in common, `:wrong_protocol`, `:not_allowed`, a hello either side can't decode) warns once, with what to do, and again only after it has been up; before, all but the first were debug.
- The revision a connection picked is kept (#70): `revision:` in `Tether.info/1`, and in the metadata of every event that has `:version`.
- A call can run before a cast sent just before it has been handled: casts wait their turn, calls don't. Now said in the README, `Tether.call/3`, `Tether.cast/3` and `Tether.Handler`, with `sync/2` as the way to wait (#73). No code change.
- Each side says its `max_frame_bytes` in the handshake, under the proofs, and a sender keeps to the other side's: a call or cast of more is `{:error, {:invalid, :too_big}}` and is not sent, and a reply of more is `{:error, :bad_reply}` to its caller. Before, it closed the connection. The two ends no longer need the same `max_frame_bytes:`.
- Left out of #43, on purpose. Capability bits: a change to what is said after the handshake is a revision, which is now negotiated, and what an application adds is its own `versions:` and `:not_understood`; bits would be a third way to say the same thing, with nothing today to set one for. An upgrade hint the application writes (a URL, a version string): no proof can cover a refusal between two ends that agreed on nothing, so it would be text from whoever answered the dial, shown to whoever runs the client. The client makes its own sentence from the revision numbers instead. Neither is ruled out for a later revision.
- Proofs: the Tamarin model is of revision 5, with new lemmas that neither side ends on a lower version, or a lower revision, than the two lists allow, and that both end with the frame sizes each really said; each has a control that must fail. The Lean laws about contract shapes are deleted with the code they were about; the law that the plain-data check never raises stays. The TLA+ models are unchanged.

### The wire: revision 2 to 4

Both ends move together. A peer on another revision is refused at the hello.

- Revision 3: casts are numbered and acknowledged once their handler has run, in a window counted in messages and in bytes. Each connection writes through a process of its own. A call carries its caller's deadline, and the caller can cancel it.
- Revision 4: a new connection replaces an old one under the same id only once its client has finished the handshake and said so.
- A client believes it was replaced only under the server's proof.
- The TLS session binding uses the exporter label `EXPERIMENTAL-hermetic`.

### Casts

- `cast/3` can answer `{:error, :busy}` (the window or the send queue is full) and `{:error, {:invalid, :too_big}}`.
- When a connection ends, its unacknowledged casts are handed back to whoever watches the peer, oldest first, before `:down`. Nothing is sent again for you.
- `sync/2` waits until every cast sent so far has been handled.

### Calls and handlers

- A call says whether it left: `:disconnected` and `:busy` were never sent; `:timeout` and `:interrupted` may have run.
- A late call or cast is never sent.
- Handlers have deadlines: a call's handler stops at its caller's deadline or `call_timeout:`; a cast's handler past `cast_timeout:` closes the connection as `:stuck`.
- A caller waiting when its peer stops is answered `:interrupted`.

### Links

- TLS 1.3 is the default. Plain TCP is `transport: :tcp`, and off loopback also needs `unencrypted: :network_encrypts`.
- TLS works with no certificates: the listener makes its own, and the secret proves each end.
- `Tether.Authority` and `identity:` give each machine a certificate of its own. It is experimental.
- `secret:` takes a list, so an old secret and a new one overlap during a change.
- The transport is a behaviour; `transport:` takes any module that implements it.

### What refuses to start

- An unknown option, or one given to the wrong side, raises and names the nearest right one.
- So do a `secret:` under 32 bytes, a `nil` in a list of secrets, a timeout of `:infinity`, and no way to know the other end (unless `anyone: true`).

### Limits and lifecycle

- Every table and queue has a named limit: peers, handshakes in progress, waiting calls, cast window, send queue, frame size.
- The listener is a supervisor. Its functions answer for a listener that is gone instead of exiting the caller.
- The listener is an ordinary `:rest_for_one` supervisor (#36): its acceptor and its peers' supervisor are started again when they crash, and one whose listening socket closes stops as `:shutdown`, with a warning saying why (it was `{:shutdown, {:not_accepting, reason}}`).
- Its peers are kept in a `Registry` under `{listener, id}`: `peers/1`, `whereis/2` and `address/1` read it without asking any of the listener's processes, and `{:via, Tether.Listener, {listener, id}}` names a peer.
- `Tether.stop/1`. Nothing a peer started outlives it.
- A peer can't make Tether log without limit: the first refusal or failed handler on a connection is logged, the rest are telemetry events.

### Telemetry

- New: `[:tether, :call, :start]`, paired with `:stop` by `:telemetry_span_context`. A call's `:duration` is measured in native time units from a native start; it was measured in milliseconds.
- New: `[:tether, :handler, :start | :stop | :exception]`, a span around each call and cast handler, in its own process.
- A call whose caller goes stops with `result: :caller_gone`.
- New: `[:tether, :cast, :unacknowledged]` and `[:tether, :handler, :failed | :timeout]`.

### The functions (no wire change)

Each renamed or changed function, with what to write instead, is in upgrading.

- `monitor/1` is `watch/1`, and gives a reference: `{:tether, ref, event}`. `unwatch/1` ends a watch. A watch hears a peer killed outright, goes on with a client its supervisor restarts by name, and says a status only when it changes.
- `port/1` is `address/1`.
- `info/1` answers `{:ok, info}`, `{:error, :disconnected}` or `{:error, :timeout}`.
- `cast/3` takes a timeout (5,000 ms by default).
- A bad timeout to `call/3`, `cast/3` or `sync/2` raises `ArgumentError`.
- A call the other side turns away at its `max_calls` is `{:error, {:remote, :busy}}`; `{:error, :busy}` is only this side's, and means nothing was sent. The frame is unchanged.
- `stop/1` exits when the process crashed while stopping, instead of answering `:ok`.
- The docs publish only the modules an application calls or configures, in groups; the rest are `@moduledoc false`. `Tether` has doctests.

### Package

- A license, this changelog, and Hex package metadata. The requirement is Elixir 1.17 on OTP 27, down from Elixir 1.20.
