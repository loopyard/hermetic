# Changelog

## Unreleased

Everything since commit `07da4c6`, the handshake revision 2 that Loopyard pinned. Moving an application across it is in [upgrading](https://github.com/loopyard/hermetic/blob/main/docs/upgrading.md).

### Seeing connections, and bounds on memory

The wire did not change (#48, #49).

- `Hermetic.connections/2` gives every peer of a listener and what it holds, asking them all at once; `Hermetic.listener_info/1` what the listener holds; `Hermetic.info/1` says much more: phase, calls and casts held and their bytes, the cast window, bytes in and out, time up, round trip, connections had, why the last ended and why the last dial failed.
- `Hermetic.kick/1` closes one connection, which then comes back.
- Events: `[:hermetic, :connection, :stats]` each heartbeat, `[:hermetic, :busy]` at each limit, and a `:duration` on a connection that ended.
- `max_call_bytes:` bounds the bytes of the other side's calls being handled; `max_peers_per_address:` the peers one address may hold on a listener.
- A client's first wait before dialing again is spread, from the floor of `backoff_ms:` to twice it.
- TCP and TLS sockets are `nodelay: true`.
- A cast not yet acknowledged is kept as its frame only.
- The soak test's rise in memory was the test's own ledger and the peers' uncollected heaps; it now checks what the library holds once collected, before and after the chaos.
- Not done, as each needs the wire to change: a ping that echoes a time (the round trip here is measured from this side's ping to its pong), a trace id in the envelope, and a `going_away` frame for deploys. Not done yet without it: a byte budget across a listener, and decoding in a process with a heap limit.

### Handlers and versions: revision 5

The wire changed. A revision 4 peer is refused `:handshake` by a revision 5 one, in either direction, and gets no call or cast through; both ends move together. Revision 5 has not run in production.

- `Hermetic.Contract` and `Hermetic.Router` are deleted (#60). Each side gives `handler:`, a module with `handle_call(message, peer)`, `handle_cast(message, peer)` or both (`Hermetic.Handler`). A message no clause matches is answered `{:error, :not_understood}` (a call) or dropped (a cast), with a `[:hermetic, :refused]` event.
- `protocol:` and `versions:` replace `contract:` and its fingerprint (#43). The hello says the protocol's name and the versions the client speaks; the server picks the highest in common, or refuses `:no_common_version` or `:wrong_protocol`. The handshake's proofs cover the name, both lists and the pick. The version is `peer.version` in a handler and `version:` in `Hermetic.info/1`.
- Hermetic no longer checks a message's fields. It still bounds a frame, decodes safely, and lets only plain data through, at most 16 deep; a struct is not plain data. Types, sizes, reply shapes, hello fields and direction are for the handler's clauses to check. The whole list is in upgrading.
- Gone with the contract: `{:error, :not_shared}`, `{:error, :no_route}`, the field reasons of `{:invalid, _}` (only `:not_plain` and `:too_big` remain), fingerprints and their pin tests, generated types, `Hermetic.Codec.valid?/2`.
- Not done from #43: the handshake's own revision is still not negotiated (one revision, the other refused), there are no capability bits, a refused old peer is not told what to upgrade to, and `max_frame_bytes` is not announced in the handshake.
- Proofs: the Tamarin model is of revision 5, with new lemmas that neither side ends on a lower version than the two lists allow. The Lean laws about contract shapes are deleted with the code they were about; the law that the plain-data check never raises stays. The TLA+ models are unchanged.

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
- `Hermetic.Authority` and `identity:` give each machine a certificate of its own. It is experimental.
- `secret:` takes a list, so an old secret and a new one overlap during a change.
- The transport is a behaviour; `transport:` takes any module that implements it.

### What refuses to start

- An unknown option, or one given to the wrong side, raises and names the nearest right one.
- So do a `secret:` under 32 bytes, a `nil` in a list of secrets, a timeout of `:infinity`, and no way to know the other end (unless `anyone: true`).

### Limits and lifecycle

- Every table and queue has a named limit: peers, handshakes in progress, waiting calls, cast window, send queue, frame size.
- The listener is a supervisor. Its functions answer for a listener that is gone instead of exiting the caller.
- The listener is an ordinary `:rest_for_one` supervisor (#36): its acceptor and its peers' supervisor are started again when they crash, and one whose listening socket closes stops as `:shutdown`, with a warning saying why (it was `{:shutdown, {:not_accepting, reason}}`).
- Its peers are kept in a `Registry` under `{listener, id}`: `peers/1`, `whereis/2` and `address/1` read it without asking any of the listener's processes, and `{:via, Hermetic.Listener, {listener, id}}` names a peer.
- `Hermetic.stop/1`. Nothing a peer started outlives it.
- A peer can't make Hermetic log without limit: the first refusal or failed handler on a connection is logged, the rest are telemetry events.

### Telemetry

- New: `[:hermetic, :call, :start]`, paired with `:stop` by `:telemetry_span_context`. A call's `:duration` is measured in native time units from a native start; it was measured in milliseconds.
- New: `[:hermetic, :handler, :start | :stop | :exception]`, a span around each call and cast handler, in its own process.
- A call whose caller goes stops with `result: :caller_gone`.
- New: `[:hermetic, :cast, :unacknowledged]` and `[:hermetic, :handler, :failed | :timeout]`.

### The functions (no wire change)

Each renamed or changed function, with what to write instead, is in upgrading.

- `monitor/1` is `watch/1`, and gives a reference: `{:hermetic, ref, event}`. `unwatch/1` ends a watch. A watch hears a peer killed outright, goes on with a client its supervisor restarts by name, and says a status only when it changes.
- `port/1` is `address/1`.
- `info/1` answers `{:ok, info}`, `{:error, :disconnected}` or `{:error, :timeout}`.
- `cast/3` takes a timeout (5,000 ms by default).
- A bad timeout to `call/3`, `cast/3` or `sync/2` raises `ArgumentError`.
- A call the other side turns away at its `max_calls` is `{:error, {:remote, :busy}}`; `{:error, :busy}` is only this side's, and means nothing was sent. The frame is unchanged.
- `stop/1` exits when the process crashed while stopping, instead of answering `:ok`.
- The docs publish only the modules an application calls or configures, in groups; the rest are `@moduledoc false`. `Hermetic` has doctests.

### Package

- A license, this changelog, and Hex package metadata. The requirement is Elixir 1.17 on OTP 27, down from Elixir 1.20.
