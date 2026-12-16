# Changelog

## Unreleased

Everything since commit `07da4c6`, the handshake revision 2 that Loopyard pinned. Moving an application across it is in [upgrading](https://github.com/loopyard/hermetic/blob/main/docs/upgrading.md).

### A slow link stays up; a peer's processes are OTP's (no wire change)

The bytes on the wire are unchanged, and so is the revision.

- A big frame on a slow link that is moving no longer ends the connection (#42). Over TCP, TLS and `:local`, bytes of a frame still arriving count as heard for `dead_after_ms:`, and a frame is written 64 KB at a time, so `send_timeout:` is a limit on each 64 KB, and no write, a heartbeat's after a big frame included, waits on more than one slice to drain. After the handshake those links carry bytes as they come (`packet: :raw`) and the peer finds the frames itself; a frame over `max_frame_bytes:` still closes the connection with `:emsgsize`.
- `Hermetic.Transport` has a new optional callback, `stream/1`. A link without it carries whole frames, as before.
- A peer's helpers are a supervision tree (#35): a supervisor of the peer's own, linked to it, holding a `Task.Supervisor` (call handlers, the dial, the handshake) and, while a connection is up, a writer and an inbox that are GenServers. The reaper, the go messages before each helper ran, and the read of the inbox's process dictionary are gone. A crash in one of them is reported; a peer killed outright logs its supervisor's exit. A peer whose supervisor goes stops as `{:supervisor_down, reason}` (it was `{:reaper_down, reason}`).
- The inbox and the writer hibernate after `hibernate_after:` rather than whenever they run out of work, and collect at once after a big frame.
- Tests: a slow link (`Hermetic.Test.SlowLink`) that a 3 MB frame takes six seconds to cross with `dead_after_ms: 2_000`, and a slow reader that an 8 MB frame takes six seconds to reach with `send_timeout: 3_000`; each fails without its half of the change.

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
