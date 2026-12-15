# Changelog

## Unreleased

Everything since commit `07da4c6`, the handshake revision 2 that Loopyard pinned. Moving an application across it is in [upgrading](docs/upgrading.md).

### The wire: revision 2 to 4

Both ends move together. A peer on another revision is refused at the hello.

- Revision 3: casts are numbered and acknowledged once their handler has run, in a window counted in messages and in bytes. Each connection writes through a process of its own. A call carries its caller's deadline, and the caller can cancel it.
- Revision 4: a new connection replaces an old one under the same id only once its client has finished the handshake and said so.
- A client believes it was replaced only under the server's proof.
- The TLS session binding uses the exporter label `EXPERIMENTAL-hermetic`.

### Casts

- `cast/2` can answer `{:error, :busy}` (the window or the send queue is full) and `{:error, {:invalid, :too_big}}`.
- When a connection ends, its unacknowledged casts are handed back to whoever monitors the peer, oldest first, before `:down`. Nothing is sent again for you.
- `sync/2` waits until every cast sent so far has been handled.

### Calls and handlers

- A call says whether it left: `:disconnected`, `:busy` and `:not_shared` were never sent; `:timeout` and `:interrupted` may have run.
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
- Its peers are kept in a `Registry` under `{listener, id}`: `peers/1`, `whereis/2` and `port/1` read it without asking any of the listener's processes, and `{:via, Hermetic.Listener, {listener, id}}` names a peer.
- `Hermetic.stop/1`. Nothing a peer started outlives it.
- A peer can't make Hermetic log without limit: the first refusal or failed handler on a connection is logged, the rest are telemetry events.

### Telemetry

- New: `[:hermetic, :call, :start]`, paired with `:stop` by `:telemetry_span_context`. A call's `:duration` is measured in native time units from a native start; it was measured in milliseconds.
- New: `[:hermetic, :handler, :start | :stop | :exception]`, a span around each call and cast handler, in its own process.
- A call whose caller goes stops with `result: :caller_gone`.
- New: `[:hermetic, :cast, :unacknowledged]` and `[:hermetic, :handler, :failed | :timeout]`.

### Package

- A license, this changelog, and Hex package metadata. The requirement is Elixir 1.17 on OTP 27, down from Elixir 1.20.
