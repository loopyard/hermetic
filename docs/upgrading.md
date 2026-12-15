# Upgrading to handshake revision 4

For whoever moves an application from an older Hermetic to this one. It was written for Loopyard, which pinned commit `07da4c6` (revision 2), and says what changes for an application like it.

## Both ends move together

The handshake's revision is 4. A peer on any other revision is refused at the hello with `:handshake`, and a client so refused keeps dialing at its backoff. Nothing else gets through: no call, no cast, not even a message telling it that it is out of date.

So an application that tells old clients to update *over Hermetic* can no longer do that across this change. Loopyard's server casts `{:unwelcome, version}` to a runner it finds too old; a runner still on revision 2 will never hear it. Before deploying the server, decide how a machine with an old runner finds out. Its log will say the handshake was refused, over and over.

Server and client usually pin Hermetic separately (Loopyard: `mix.exs` and `runner/mix.exs`). Change both pins in one commit.

## What refuses to start now

Each of these raises `ArgumentError` at start, with the reason, instead of misbehaving later.

| What | Was | Now |
|---|---|---|
| An option Hermetic doesn't know | ignored | refused, with the nearest name it does know |
| A client option on a listener (`host:`, `backoff:`, `connect_timeout:`), or a listener option on a client (`max_peers:`, `max_handshakes:`, `handshake_timeout:`, `backlog:`) | ignored | refused |
| `secret:` under 32 bytes, or a list with an empty entry | accepted | refused |
| No way to know the other end (no `secret:`, no `identity:`, no checked certificates) | accepted | refused, unless `anyone: true` |
| A timeout of `:infinity` on an option | accepted | refused |
| `max_send_queue:` said smaller than `max_frame:` | | refused |

With no `transport:`, the link is now TLS 1.3. `transport: :local` and `transport: :memory` are unchanged. Plain TCP is `transport: :tcp`, and off loopback also needs `unencrypted: :network_encrypts`.

## Casts are acknowledged, and can be turned away

Before, a cast was `:ok` and that was all anyone knew. Now the receiver acknowledges each cast once its handler has run, and a sender may hold only so many unacknowledged.

- `cast/3` can answer `{:error, :busy}`: the window is full (`max_casts`, `max_cast_bytes`) or the send queue is (`max_send_queue`). Nothing was sent. Decide what the caller does: drop, wait, or try again.
- `cast/3` can answer `{:error, {:invalid, :too_big}}` for a cast bigger than the whole byte window.
- When a connection ends, whoever called `watch/1` is sent `{:hermetic, ref, {:unacknowledged, casts}}`, oldest first, before `{:hermetic, ref, :down}`. These may or may not have been handled. Hermetic does not send them again; an application that must not lose them does, and makes its handlers safe to run twice. A catch-all clause for `{:hermetic, _, _}` already swallows this message, which means losing those casts silently, as before.
- `sync/2` waits until every cast sent so far has been handled.

## A big `max_frame:` is still one setting

`max_cast_bytes` (16 MB) and `max_send_queue` (8 MB) default to at least one `max_frame`, so raising `max_frame:` alone still works: Loopyard's 96 MB frames need nothing more. Each connection can then hold up to that much waiting to be written, and that much unhandled, so count it against memory: `max_peers` times the two.

## Handlers have deadlines

| Handler | Limit | Past it |
|---|---|---|
| Of a call | the sooner of the caller's timeout and `call_timeout:` (60 s) | The handler is killed; the caller is told `:timeout` |
| Of a cast | `cast_timeout:` (60 s) | The connection is closed as `:stuck`; the sender gets its unacknowledged casts back |

A cast handler that does slow work in place (a long write, a call to something that blocks) will now end the connection. Hand slow work to another process and return, or raise `cast_timeout:`.

## A connection is replaced only by one that is there

A second connection under the same id still replaces the first. It now does so only once its client has finished the handshake and said so, so a connection attempt the client gave up on can no longer push out the one that works. Nothing to change in the application. Between a client's `:up` and the listener showing it in `peers/1` there is now one more frame's wait.

`{:hermetic, ref, :replaced}` still means this client has been told to stop for good, and it will not dial again.

## What a call can answer

Loopyard makes no calls today. For when it does:

| Answer | The handler |
|---|---|
| `{:error, :disconnected}`, `:busy`, `:not_shared`, `{:invalid, _}` | did not run: nothing was sent |
| `{:error, :refused}`, `{:remote, :busy}`, `:no_route` | did not run: the other side turned it away |
| `{:error, :timeout}`, `:interrupted` | may have run |
| `{:error, :raised}`, `:bad_reply` | ran, and failed |

A caller waiting when its peer is stopped is now answered, not left to see the peer exit.

## The listener is a supervisor

`Hermetic.Listener.start_link/1` still returns a pid that can be registered and given to `peers/1`, `whereis/2`, `address/1`, `broadcast/2` and `stop/1`. It is a supervisor now, so `:sys.get_state/1` on it shows nothing useful. Those functions answer `[]`, `nil` or `{:error, :disconnected}` for a listener that is gone; they no longer exit the caller.

A listener killed outright and restarted by its supervisor waits up to two seconds for its own remains to let go of the address.

## After upgrading, check

1. Both ends start. A refused option names itself in the error.
2. A client connects, and the listener shows it in `peers/1`.
3. Cut the link (stop the server, or the network): the client's watch says `:down`, then `:up` by itself, and the application's own resend, if it has one, runs.
4. Start a second client under the same id: the first is told `:replaced` and stays down.
5. An old client against the new server is refused, and says so in its log.
6. Attach to telemetry if it matters: `[:hermetic, :connection, :up | :down | :replaced]`, `[:hermetic, :refused]`, `[:hermetic, :cast, :unacknowledged]`, `[:hermetic, :handler, :failed | :timeout]`.

Limits and what happens at each are in [operations](operations.md).

## After revision 4: API changes (no wire change)

These change what an application writes, not what goes on the wire: a peer with them talks to one without them, both at handshake revision 4. Each row is old → new.

| Old | New | Why |
|---|---|---|
| A listener's options encrypted under a key the BEAM keeps (`Hermetic.Sealed`), so a child spec printed ciphertext | Gone. A child spec holds the options as given | A child spec that opened only in the BEAM that made it was a surprise, and the key took a `:global` lock |
| `secret:` and `identity:` take a value | They also take a function of no arguments or `{module, function, arguments}`, called as each process that needs it starts; a function may give a list of secrets, the current one first | So the child spec holds `{System, :fetch_env!, ["RELAY_SECRET"]}`, not the secret. A value still works, and is visible in the child spec of the supervisor above |
| `heartbeat:` | `heartbeat_ms:` | Every duration says its unit: `_ms`, or `_timeout` for one at whose end something is given up |
| `dead_after:` | `dead_after_ms:` | As above |
| `shutdown_grace:` | `shutdown_grace_ms:` | As above |
| `backoff: {min_ms, max_ms}` | `backoff_ms: {min, max}` | As above |
| `max_frame:` | `max_frame_bytes:` | Every byte limit says bytes, as `max_cast_bytes:` did |
| `max_hello:` | `max_hello_bytes:` | As above |
| `max_send_queue:` | `max_send_queue_bytes:` | As above |
| `call_timeout:` | `call_handler_timeout:` | It limits this side's handler of the other side's call, not a call this side makes (that is `call/3`'s timeout) |
| `cast_timeout:` | `cast_handler_timeout:` | As above, for a cast's handler |
| `transport: :ssl` (and `info(peer).link == :ssl`) | `transport: :tls` (`:tls`); `:ssl` is refused | It names the link (`Hermetic.Transport.TLS`), not Erlang's module. No alias: one name for one thing |
| `unencrypted: :network_encrypts` | `network_encrypts: true` | An option with one legal value; the claim is now the option's name, typed out like `anyone: true` |
| `authenticate_timeout: :infinity` | refused | An option that is a timeout never takes `:infinity`. `call/3` and `sync/2` still do: there only the caller waits |
| A bad option: `Hermetic.connect/1` and `Hermetic.listen/1` returned `{:error, {%ArgumentError{}, _}}` from the started process | They raise `ArgumentError` in the caller, before anything starts; so does building a child spec. A `secret:` given as a function is still checked as it is called, so a bad one is the start's `{:error, _}` | One schema (in `lib/hermetic/options.ex`), checked where the mistake was made. Each refusal names the key, why, and the nearest valid name; an old name says its new one |
| `role:` and `listener:` accepted from you | refused as unknown | They are Hermetic's own, set on the peers a listener starts |
| `Hermetic.Transport`'s `kind`; its `handshaking` and `handshaken` taking options | `kind` gone (`transport:` resolved, default `:tls`); the two take the frame cap in bytes | A link no longer reads a default the options already resolved |
| `Hermetic.connect/1` or `{Hermetic.Peer, opts}` in a supervisor | `{Hermetic.Client, opts}` as a child (`Hermetic.Client.start_link/1`, `child_spec/1`), called by its `name:` | Supervision is the front door: a connection is a child like any other. `Hermetic.connect/1` stays, a thin alias of `Hermetic.Client.start_link/1` for a script or a test |
| `Hermetic.listen/1` | `{Hermetic.Listener, opts}` as a child (`Hermetic.Listener.start_link/1`, `child_spec/1`) | As above. `Hermetic.listen/1` stays, a thin alias of `Hermetic.Listener.start_link/1` |
| The types `Hermetic.peer()` and `Hermetic.listener()` were `pid()` | `GenServer.server()` | A child is reached by its `name:` (an atom or `{:via, _, _}`), which `call/3`, `cast/2`, `broadcast/2` and `monitor/1` already took |
| A listener's registrar, peer supervisor and acceptor were fixed children | Added as it starts, the registrar `restart: :temporary, significant: true`; the listener ends when it does | So no supervisor keeps the options a literal secret was given in. Nothing an application calls changed |
| A listener whose listening socket closed stopped as `{:shutdown, {:not_accepting, reason}}` | It stops as `:shutdown`, and logs a warning with the reason | The listener is an ordinary supervisor ([#36](https://github.com/loopyard/hermetic/issues/36)): its acceptor is `significant`, and a supervisor that shuts itself down says `:shutdown`. A `:permanent` child, the default, is still started again |
| A listener's acceptor or peers' supervisor crashing stopped the listener | Each is started again by the listener, as any child is | As above. Only the registrar, which holds the listening socket, ends the listener |
| `Hermetic.peers/1`, `whereis/2`, `port/1` asked the listener's registrar | They read the `Hermetic.Listeners` registry: they answer while the listener is busy, and `port/1` answers until its registrar has stopped | As above. A peer can be named `{:via, Hermetic.Listener, {listener, id}}` |
| `:ok = Hermetic.monitor(peer)`, then `{:hermetic, pid_or_name, event}` | `ref = Hermetic.watch(peer)`, then `{:hermetic, ref, event}`; match on `ref` | The old message carried the name for a peer that wasn't running and the pid for one that was, so matching on either worked only sometimes. A reference, as `Process.monitor/1` gives |
| A monitor could not be undone | `Hermetic.unwatch(ref)`, which also takes the watch's messages out of the mailbox | What can be started can be stopped |
| `monitor/1` twice sent everything twice | Each `watch/1` is its own reference; within one, a status comes only when it changes (`:down` never twice in a row) | |
| A peer killed outright said nothing to its monitors | Its watchers hear `:down` | The watch monitors the peer itself; nothing of a killed peer's runs to say so |
| A monitor was lost when the client's supervisor restarted it | A watch by name goes on with the new process: `:up` comes again when it connects | The README promised it, and it wasn't so |
| `Hermetic.port(listener)` | `Hermetic.address(listener)`; the same answer (a port, a `:local` path or a `:memory` address, or nil) | It is not always a port |
| `Hermetic.info(peer)`: the map, `%{status: :down}` for a peer not running, `%{status: :unresponsive}` for a busy one | `{:ok, info}`, `{:error, :disconnected}` or `{:error, :timeout}`. A running peer that isn't connected is still `{:ok, %{status: :down}}` | One shape: two maps with different keys made `info.link` crash on one of them |
| `Hermetic.cast(peer, message)` waited for a busy peer 5 s, fixed | `Hermetic.cast(peer, message, timeout)`; the default is still 5,000 ms | A hidden limit |
| A bad timeout: `call/3` answered `{:error, {:invalid, :timeout}}`, `sync/2` raised `FunctionClauseError` | `call/3`, `cast/3` and `sync/2` all raise `ArgumentError` | It is a mistake in the code, not something the network did |
| `{:error, :busy}` from `call/3`, whichever side was full | `{:error, :busy}`: this side was full and sent nothing. `{:error, {:remote, :busy}}`: the other side said its `max_calls` were running and it did not run the call. A clause matching `{:error, :busy}` no longer sees the second | "Nothing was sent" was the untrusted peer's word in the second case. The wire is unchanged: it still sends `{:fail, ref, :busy}` |
| `Hermetic.stop/1` swallowed every exit | `:ok` for a process not running or one that ended in order meanwhile (`:normal`, `:shutdown`); it exits if the process crashed while stopping, or was killed | A crash in a stop was hidden |
| `Hermetic.Peer`, `Peer.Core`, `Calls`, `Casts`, `Codec`, `Canonical`, `Handshake`, `Outbox`, `Running`, `Backoff`, `Listener.Registry`, `Listener.Admission` in the docs | Internal (`@moduledoc false`): still there, no longer documented or promised | A published module is a promise. Code that calls one of them directly should stop |

A name no process has still answers `{:error, :disconnected}` from `call/3`, `cast/3` and `sync/2`, as a client being restarted does, so a misspelt name is a call that never works. Check the names in a test.

To find Loopyard's uses: `Hermetic.monitor(`, `{:hermetic, ` in `handle_info` and `receive`, `Hermetic.port(`, `Hermetic.info(`, and any `{:error, :busy}` after a `call`.
