# Upgrading

For whoever moves an application from an older Tether, or from Hermetic, as it was called before, to this one. It was written for Loopyard and says what changes for an application like it. The first part is the rename; the next changes the wire of revision 5 before it is deployed anywhere; the parts after it are what changed since revision 5 without changing the wire; then the move from handshake revision 4 to 5; the rest is the older move from revision 2 (commit `07da4c6`) to 4, kept for whoever still has to make it.

## Renamed from Hermetic to Tether (no wire change)

The library was called Hermetic. Nothing on the wire changed: a peer built with Tether talks to one built with Hermetic at the same revision, so the server and its clients can move one at a time. The names an application uses all changed, and moving one is a find and replace across its code, config and tests, in this order:

| Find | Replace with |
|---|---|
| `{:hermetic, github: "loopyard/hermetic", ...}` in `mix.exs` | `{:tether, "~> 0.1"}` from Hex, or `{:tether, github: "loopyard/tether", ...}` |
| `:hermetic` as an application (`extra_applications`, `Application.ensure_all_started(:hermetic)`, `Application.stop(:hermetic)`) | `:tether` |
| `Hermetic.` and `Hermetic` (every module: `Hermetic.Handler`, `Hermetic.Client`, `Hermetic.Listener`, `Hermetic.Authority`, `Hermetic.Transport.*`, `Hermetic.Telemetry`) | `Tether.` and `Tether` |
| `{:hermetic, ref, event}` in a `receive`, `handle_info/2` or `assert_receive` | `{:tether, ref, event}` |
| `[:hermetic, ...]` in `:telemetry.attach/4`, `attach_many/4` and metrics definitions | `[:tether, ...]` |
| `"hermetic: "` in anything that reads the logs | `"tether: "` |

Then run `mix deps.unlock hermetic` and `mix deps.get`. A search for `hermetic` in the application afterwards should find nothing. Registered names changed the same way (`Tether.Supervisor`, `Tether.Listening`, `Tether.Listeners`, `Tether.Watchers`), which matters only to code that looked them up itself.

What still says `hermetic` is on the wire, and is not for an application to change: the label of every proof starts `"hermetic "`, the TLS exporter label is `EXPERIMENTAL-hermetic`, and a listener with no identity makes itself a certificate named `hermetic` ([wire](wire.md)).

## Big messages go in parts (a wire change, still revision 5)

One big frame used to hold up everything behind it on its connection ([#47](https://github.com/loopyard/hermetic/issues/47)). Loopyard sends frames of up to 96 MB, and on a link of a few Mbit/s a call of a kilobyte behind one waited minutes and timed out, though it had never left; heartbeats, acknowledgements and cancels waited too. Now a call's message, a cast's message or a reply of more than 64 KB goes in parts of 64 KB, after a frame that says how long it is, and the frames made after it go between the parts. A small call behind a 6 MB cast on a 500 KB/s link is answered in a fraction of a second, where it used to time out after twelve.

This changes what is on the wire, and the revision stays 5: no revision 5 build is deployed yet. Both ends move together. A build from before this change that is sent a message in parts closes the connection as `:not_an_envelope`; a build with it takes whole messages of any size from one without it. Deploy the server and its clients from the same Tether.

Nothing to change in your code. What you may see:

| Before | Now |
|---|---|
| A call behind a big message waited for all of it, and could time out without having left | It waits for one part of it, 64 KB |
| A call whose caller timed out while it waited to be written was still sent, then cancelled | It is dropped by the writer, never sent; its caller is told `:timeout` at its time, as before |
| A call of the other side's ran when its whole frame had come, and `call_handler_timeout:` counted from then | The same: a call in parts takes its slot and its bytes against `max_call_bytes:` when its frame comes, and its handler starts, with its deadline, when its last part does |
| A cast arriving whole was handed to the inbox at once | A cast in parts, and any cast after it, is handed on once it is whole; `cast_handler_timeout:` counts from then |
| `max_frame_bytes:` bounded a frame | It bounds a message, whether it comes whole or in parts; parts are 64 KB, so no frame on the wire after the handshake is bigger than that, but a reply or a message of 64 KB or less |
| `bytes_in` and `bytes_out` in `Tether.info/1` counted frames | `bytes_out` counts a message in parts as its frame and its message; `bytes_in` counts the frames as they come, parts included |

A receiver holds at most one message in parts at a time as it comes in, and the rest are counted where they would be counted whole: a cast in the window (`max_cast_bytes:`), a call in `max_call_bytes:`. So the memory a connection can be made to hold grows by at most one reply of `max_frame_bytes:` ([operations](operations.md#how-much-memory-a-connection-can-hold)).

## A listener's budget (no wire change)

The wire is unchanged: upgrade either end first ([#48](https://github.com/loopyard/hermetic/issues/48)). Nothing to change in your code unless your listener holds more than a gigabyte of its clients' calls and casts at once.

| Before | Now |
|---|---|
| Each connection held to its own `max_call_bytes` and `max_cast_bytes`, and nothing across them | All of a listener's connections held together to `max_listener_bytes:` (1 GB, or `max_call_bytes` + `max_cast_bytes` if that is more). Refused at start if smaller than `max_frame_bytes` |
| A call past `max_call_bytes` was `{:remote, :busy}` | So is one past `max_listener_bytes`, on whichever connection it comes |
| A cast within its window was always taken | One that would take the listener past `max_listener_bytes` closes its connection (`:overloaded` on the server; the client sees the link close), and its client is given its unacknowledged casts back, as at any drop |
| `Tether.listener_info/1` | also `held_bytes:` and `max_listener_bytes:` |
| A frame of any shape up to `max_frame_bytes` was decoded by the connection's process | One over 64 KB that is not a tuple of atoms, integers and binaries closes the connection as `:not_an_envelope`, undecoded. A peer running Tether never sends one |

Loopyard's server, with 96 MB frames and 1,000 peers, gets 1 GB: ten 96 MB calls or casts in flight across all its runners at once. If it needs more, set `max_listener_bytes:` to what the machine can hold, with docs/operations.md's arithmetic (decoded, a message can be up to 16 times its bytes).

## Big messages cost their own process (no wire change)

The wire is unchanged: upgrade either end first ([#68](https://github.com/loopyard/hermetic/issues/68), [#69](https://github.com/loopyard/hermetic/issues/69), [#74](https://github.com/loopyard/hermetic/issues/74)). Nothing to change in your code. What moved: a message is checked and encoded in the process that calls `Tether.call/3` or `cast/3`, a call's message is decoded in its handler's process and its reply encoded there, a cast is decoded in the inbox, and a reply in its caller. The connection's process only frames bytes and keeps its limits, so one big message no longer holds up every other call on the connection, nor its heartbeats.

| Before | Now |
|---|---|
| `Tether.call(down_peer, %{pid: self()})` was `{:error, :disconnected}` | `{:error, {:invalid, :not_plain}}`: the message is checked before the peer is asked |
| A reply the caller can't decode was `result: :reply_not_understood` in `[:tether, :call, :stop]` | `result: :ok` there (a reply came); the caller then gets `{:error, :reply_not_understood}` and the connection a `[:tether, :refused]` event with `what: :reply`, as before |
| A call that was not plain data, or did not decode, was answered at once and took no handler slot | It takes a slot until its handler's process finds so, and is answered `:refused` or `:not_understood` then; at `max_calls:` it is answered busy, like any call |
| A refused cast was a `[:tether, :refused]` event as it arrived | The event comes when the cast's turn in the inbox comes |
| Each small frame was its own write | Small frames waiting behind one another go in one write |

If you call the connection's process with `GenServer.call/3` yourself rather than through `Tether`, don't: a call or cast handed to it as a term, not as the bytes `Tether` makes, is answered `{:error, {:invalid, :not_plain}}` and never sent.

## Identity: clients name their server, server certificates last 30 days (no wire change)

Only for applications that give `identity:` ([#50](https://github.com/loopyard/hermetic/issues/50)). The wire is unchanged: upgrade either end first.

| Before | Now |
|---|---|
| A client took any server certificate the root issued with the server role | A client with `identity:` says which server it means: `server: "hq"`. Another name is refused, and the dial fails as `:wrong_server`. Without `server:` the client raises at start; `server: :any` is the old behaviour, said out loud |
| `issue(authority, "hq", :server)` never expired | It lasts 30 days. Renew it before then, or issue it with `days: :never` |
| `days: nil` meant no expiry, and `days: 0` raised `FunctionClauseError` | `days: :never` means no expiry; anything but a positive integer or `:never` raises `ArgumentError` |
| A listener showed the certificate it started with | A listener whose `identity:` is a function calls it for each connection, so a renewed certificate is shown without a restart |
| A link of your own implemented `handshake(socket, timeout)` | It implements `handshake(socket, opts, timeout)`; `opts` are the listener's, with `identity:` as given for this connection |

What to do, in this order:

1. Add `server:` to every client with `identity:`, naming the server's certificate (`Tether.Authority.name(hq.certificate)`).
2. Give the listener `identity:` as a function that reads where you keep the server's certificate, and renew it there on a schedule ([operations](operations.md#the-servers-certificate-lasts-30-days-renew-it-where-the-listener-reads-it)). A server certificate issued before this change has no end date and keeps working; the next one you issue has one.

## Since revision 5: a slow link stays up, and a peer's processes are OTP's (no wire change)

Nothing here changes the wire. A peer with these changes talks to one without them, both at revision 5: the bytes on the wire are the same.

### A big frame on a slow link is no longer a dead connection

Loopyard's runners send frames of up to 96 MB, some over slow uplinks. Before, both ends gave up on such a frame while its bytes were still arriving ([#42](https://github.com/loopyard/hermetic/issues/42)):

| Side | Before | Now |
|---|---|---|
| Reading it | Heard nothing until the frame was whole. Past `dead_after_ms:` it went down as `:silent` | Bytes of a frame still arriving count as heard. `dead_after_ms:` is how long nothing at all arrives |
| Writing it | The whole frame was one write. The next write, a heartbeat's, waited for all of it to drain, and past `send_timeout:` the connection went down as `{:send, :timeout}` | A frame is written 64 KB at a time. `send_timeout:` is spent on each 64 KB: no write waits on more than one slice to drain |

So at the defaults a 96 MB frame no longer has to cross in 45 seconds; a link that moves 64 KB in 45 seconds keeps it going. What is still cut off: a reader that takes nothing for `send_timeout:`, and a link on which nothing arrives for `dead_after_ms:`. Nothing to change in your code. If you raised `dead_after_ms:` or `send_timeout:` only so big frames would get through, you can lower them again.

This holds over TCP, TLS and `:local`. Once the handshake is done each of them is switched to carry bytes as they come (`packet: :raw`), and the peer finds the 4-byte-length frames in them itself; a frame over `max_frame_bytes:` still closes the connection, still with `:emsgsize`, now as soon as its length arrives. `:memory` carries whole frames as before.

A transport of your own (`transport: SomeModule`) can do the same by implementing the new optional callback `Tether.Transport.stream/1`: from then on `send/2` writes what it is given and a message delivered by `next/1` holds whatever bytes came. One without it carries whole frames, as before, and does not get the two changes above.

### A replaced client stands by instead of stopping

A client told `:replaced` used to stop dialing and stay alive, down, until something restarted it ([#44](https://github.com/loopyard/hermetic/issues/44)). Now it waits, as after any drop, and dials again as the same run. The listener turns it away while the newer connection holds the id (and for `dead_after_ms` plus `heartbeat_ms` after that one goes), so it never takes the id back; once the id is free, it comes up by itself.

| Case | Before | Now |
|---|---|---|
| Two machines started with one id | the first stays down for good | one is up, the other waits, and takes over if the first goes |
| A rolling deploy (new release up before the old is stopped) | the old release stays down until stopped | the same, but it is still dialing now and then, and is turned away each time |
| Someone with the secret claims a client's id | the client stays down until restarted | the client comes back once they leave |

`Tether.watch/1` still says `:replaced` when it happens, and `:up` if it comes back. `Tether.info/1` says `phase: :replaced` while it waits. If your application restarted a client when it heard `:replaced`, stop: a restarted client is a new run the listener doesn't know, and it takes the id back from the one that replaced it. A `[:tether, :refused]` event with `[:hello, :replaced]` on the listener, each time a stale client is turned away, is expected.

### `max_calls` is per connection

`max_calls:` bounds the handlers of one connection ([#66](https://github.com/loopyard/hermetic/issues/66)). When a connection of an id ends and the next comes up, the old one's handlers are stopped, but a server peer killed outright has them killed just after it, by its own supervisor, so for that moment both connections' handlers can run. Nothing to change; don't read `max_calls` as a bound per client across reconnects.

### A peer's processes are a supervision tree

A peer used to spawn its helpers by hand and keep them in check with a "reaper" process of its own ([#35](https://github.com/loopyard/hermetic/issues/35)). Now:

```
Tether.Peer                 the process you call
└─ Tether.Peer.Supervisor   linked to the peer; goes with it however it goes
   ├─ Task.Supervisor         a task per call handler, and the dial or the handshake
   ├─ Tether.Peer.Writer    a GenServer, while a connection is up
   └─ Tether.Peer.Inbox     a GenServer, while a connection is up
```

What an application sees of that:

| Before | Now |
|---|---|
| A peer killed outright (`Process.exit(peer, :kill)`) took its helpers silently | Its supervisor ends with reason `:killed` and logs an error report, as any OTP supervisor whose parent is killed does |
| A helper that crashed left no crash report | The writer and the inbox are GenServers, the handlers tasks: a crash is reported, with `$ancestors` |
| `:sys.get_state(peer).reaper`; a peer whose reaper was killed stopped as `{:reaper_down, reason}` | `:sys.get_state(peer).supervisor`; a peer whose supervisor goes stops as `{:supervisor_down, reason}` |
| The inbox and the writer hibernated each time they had nothing to do | They hibernate after `hibernate_after:` idle, as the peer does, and collect at once after a big frame |

Calls queued in a peer's mailbox when it stops are still answered `{:error, :disconnected}`, and every process of a peer is still gone when `Tether.stop/1` returns.
For whoever moves an application from an older Tether to this one. It was written for Loopyard and says what changes for an application like it. The first part is what changed without touching the wire (seeing connections, bounds on memory); then the move from handshake revision 4 to 5; the rest is the older move from revision 2 (commit `07da4c6`) to 4, kept for whoever still has to make it.

## Seeing connections, and bounds on memory

Nothing here changes the wire: a peer with these changes talks to one without them. What an application may notice:

| What | Before | Now |
|---|---|---|
| `Tether.info/1` | status, id, protocol, version, hello, `pending`, `running`, `unacknowledged`, `send_queue`, `quiet_ms`, `link` | all of those, and `phase`, `running_bytes`, `syncs`, `unacknowledged_bytes`, `cast_window`, `unhandled`, `bytes_in`, `bytes_out`, `up_ms`, `rtt_ms`, `connections`, `failed_dials`, `last_down`, `dial_error` (`t:Tether.info/0`). A test that matches the whole map breaks; one that matches some keys does not |
| Every connection of a listener | `Tether.peers/1` and `info/1` on each, one at a time | `Tether.connections/2`: every peer, asked at once, with what each holds |
| A listener | `Tether.address/1` | `Tether.listener_info/1`: peers, handshakes, limits, accepted, turned away |
| Closing one connection to let it come back | `Tether.stop/1` on a server peer | `Tether.kick/1`, on either side. The connection's reason is `:kicked` |
| `[:tether, :connection, :down \| :replaced]` | measurements `%{}` | `%{duration: native}`, how long it was up |
| New events | | `[:tether, :connection, :stats]` each heartbeat, `[:tether, :busy]` at each limit (`Tether.Telemetry`) |
| The other side's calls being handled | at most `max_calls` | also at most `max_call_bytes:` of them as they came (16 MB, or `max_frame_bytes`); past it `{:remote, :busy}` to the caller. Refused at start if smaller than `max_frame_bytes` |
| Connections from one address | no limit but `max_peers` | `max_peers_per_address:` on a listener, default `max_peers`, so nothing changes until you set it |
| The first wait before a client dials again | exactly the floor of `backoff_ms:` | anywhere from the floor to twice it, so clients that lost a server together come back spread out |
| TCP and TLS sockets | Nagle on | `nodelay: true`; `socket: [nodelay: false]` turns it back off |
| A cast not yet acknowledged | kept as the message and, while queued, its frame | kept as its frame only, read back if it is handed back. What is handed back is equal to what was cast |

Loopyard's server, with 96 MB frames, gets `max_call_bytes` of 96 MB by default: one frame-sized call at a time, where before there could be `max_calls` of them. Set it higher if it really runs several big calls at once; docs/operations.md has the arithmetic for what each connection can hold.

## Revision 4 to 5: handlers and versions

The contract is gone. In its place each side has a callback module, and the two agree on a protocol's name and a version number in the handshake. This changes the wire, so both ends move together: a revision 4 peer that dials a revision 5 listener is refused `:handshake`, and a revision 5 client that dials a revision 4 listener is refused `:not_a_hello`. Neither gets a call or a cast through, and a refused client keeps dialing at its backoff. Deploy the server and its clients in one step, and expect clients not yet updated to log the refusal until they are.

This is meant to be the last time both ends have to move together. From revision 5 each end says which revisions of the wire it speaks, and the two use the newest they share: see "After revision 5" below.

### 1. Delete the contract and the routers, and write a handler

A handler is a module with `handle_call/2`, `handle_cast/2` or both. Each takes the message as it was sent and the peer.

```elixir
# Before
defmodule Shop.Protocol do
  use Tether.Contract
  hello [shop: {:string, max: 32}], from: :client
  call :charge, [card: {:string, max: 19}, cents: {:integer, min: 1, max: 50_000}],
    from: :client, reply: [approved: [balance: :integer], declined: [reason: :atom]]
end

defmodule Shop.Router do
  use Tether.Router, contract: Shop.Protocol, role: :server
  call :charge, Shop.Cards, :charge, peer: true
end

# After
defmodule Shop.Handler do
  @behaviour Tether.Handler

  @impl true
  def handle_call({:charge, card, cents}, peer)
      when is_binary(card) and byte_size(card) <= 19 and cents in 1..50_000 do
    Shop.Cards.charge(card, cents, peer)
  end
end
```

What `handle_call/2` returns is the reply: the caller gets `{:ok, reply}`. What `handle_cast/2` returns is ignored. There is no state kept for a connection between messages; what a handler needs to know about the peer is in `peer.id`, `peer.hello`, `peer.assigns` and `peer.version`. Each message still runs in a process of its own, under `max_calls`, the cast window and the handler deadlines, as before.

A message no clause matches is "not understood": a call is answered `{:error, :not_understood}` and a cast is dropped, with a `[:tether, :refused]` event either way. Only a missing clause of `handle_call/2` or `handle_cast/2` itself counts. A `FunctionClauseError` raised deeper, in a function the handler calls, is a handler that failed, as any other raise is (`{:error, :raised}`). So do not write a catch-all clause unless you mean to answer everything.

### 2. Change the options

| Old | New |
|---|---|
| `contract: Shop.Protocol` | `protocol: "shop"`, a name of 1 to 255 bytes (an atom is taken as its name), and `versions: [1]`, the versions this side speaks: 1 to 32 different whole numbers from 1 to 2,147,483,647. `versions:` defaults to `[1]` |
| `router: Shop.Router` | `handler: Shop.Handler` |

`contract:` and `router:` are refused at start, and the error names the new option. A side that only calls and casts, and answers nothing, needs no `handler:`.

The two sides must say the same `protocol:`. The server picks the highest version both speak, and both ends prove they saw the same name, the same two lists and the same pick, so nobody between them can move a connection to a lower version than the two would have chosen. The version reaches the handler as `peer.version` and `Tether.info/1` as `version:`.

| A client sees | When |
|---|---|
| `:wrong_protocol` | the listener's `protocol:` is another name |
| `{:no_common_version, theirs, hint}`, and a warning in its log | the two lists share no number; `theirs` is the listener's list, and the warning says which end to upgrade |
| `:handshake` | this client is on revision 4 or before, and the listener on 5 |
| `:not_a_hello` | this client is on revision 5, and the listener on 4 or before |
| `{:no_common_revision, theirs, hint}`, and a warning in its log | both ends are on revision 5 or later, and share none (see "After revision 5") |

### 3. Check in your clauses what the contract checked for you

This is what the change costs. The contract checked every message on both sides before your code saw it. Now Tether checks only this:

- a frame is at most `max_frame_bytes:`, and a hello at most `max_hello_bytes:`;
- it decodes safely: no new atoms are made, and no function, pid, port or reference is let through;
- a message, a reply and a hello are plain data: numbers, binaries, atoms, lists, tuples and maps of them, at most 16 deep. A struct is not plain data: turn it into a map before sending it.

Everything else is yours to check, in the guards and bodies of your clauses:

| The contract did | Now |
|---|---|
| Refused a message whose name it did not list | A message no clause matches is `:not_understood`. Any atom the receiving BEAM already knows can arrive |
| Checked each field's type: integer, string, boolean, `one_of`, list, map, tuple | Not checked. Guard on it |
| Bounded a string's or binary's bytes, a list's or map's items, an integer's range (64 bits by default) | Not bounded, short of the frame. Guard on `byte_size/1`, `length/1`, a range |
| Checked a string was valid UTF-8 | Not checked. `String.valid?/1` where it matters |
| Checked a reply against the shapes the call allowed, on both sides | Only that it is plain data: a handler that returns a pid or a struct fails the call as `:bad_reply`. The caller must check what it gets |
| Checked the hello's fields before `authenticate:` ran | Only that it is a map of plain data. `authenticate:` must match on what it reads, and refuse what it does not expect |
| Refused a message sent in the wrong direction (`from:`) | Each side understands what its own handler has clauses for |
| Refused a call or cast before sending when the other side's contract lacked it (`{:error, :not_shared}`) | Gone. It is sent, and the other side answers `:not_understood`. Branch on `peer.version` or `Tether.info/1`'s `version:` to know beforehand |
| Checked an outgoing message against the contract (`{:error, {:invalid, reason}}`) | Only `{:invalid, :not_plain}` and `{:invalid, :too_big}` remain |
| Compared fingerprints, so two builds of one contract that differed anywhere were told apart | The version number is what you say it is. Change the meaning of a message without a new number and nothing notices |
| Generated types for messages and replies, and checked at compile time that a router's functions existed | Gone. `@impl true` and the compiler's checks on your clauses are what is left |
| Pin tests on a contract's fingerprint | Gone, with `Tether.Contract.fingerprint/1` |

### 4. Change what you match on

| Old | New |
|---|---|
| `{:error, :no_route}` | `{:error, :not_understood}` |
| `{:error, :not_shared}` | gone; see above |
| `{:error, {:invalid, reason}}` with a field's reason | `{:invalid, :not_plain}` or `{:invalid, :too_big}` |
| `Tether.info/1`: `contract:`, `shared:` | `protocol:`, `version:`, and `revision:`, the revision of the wire |
| Telemetry metadata `:shared` | `:version` and `:revision` |
| `[:tether, :refused]` reasons | `:not_plain`, `:undecodable`, `:not_understood`, `:no_handler`; `what:` may be `:reply` too |
| `{:error, :interrupted}`, and the connection closed as `:not_a_term`, for a call, cast or reply naming an atom the receiver never loaded | `:not_understood` for a call, a dropped cast, `{:error, :reply_not_understood}` for a reply; the connection stays up (see 7) |
| `Tether.Contract`, `Tether.Router`, `Tether.Codec.valid?/2` | deleted |

### 5. Changing the protocol later

Adding a message needs no new version: write the clause, and an older peer answers `:not_understood`. Changing what a message means does: add a number to `versions:` on both sides, branch on `peer.version`, and drop the old number once nothing speaks it. More in [evolving](evolving.md).

To find Loopyard's uses: `Tether.Contract`, `Tether.Router`, `contract:`, `router:`, `:no_route`, `:not_shared`, `shared:`, `fingerprint(`, and any type from a generated contract.

### 6. `max_frame_bytes:` no longer has to match

Each side now tells the other the largest frame it reads, and a sender keeps to it. Loopyard's server and runner each set `max_frame_bytes:`; they no longer have to say the same number, and a mismatch no longer drops the connection.

| Sending more than the other side reads | Was | Now |
|---|---|---|
| `call/3`, `cast/3` | sent; the other side closed the connection | not sent: `{:error, {:invalid, :too_big}}`, and the connection stays up |
| a handler's reply | sent; the caller's side closed the connection | the caller is told `{:error, :bad_reply}`; the handler's side logs why, once a connection |

So `{:invalid, :too_big}` can now come back from `call/3` too, and from a `cast/3` that is within `max_cast_bytes`.

### 7. A new atom fails one message, not the connection

A BEAM decodes only atoms it has already loaded. Before, a call, a cast or a reply that named an atom the other side's code had never loaded could not be decoded at all: the connection closed as `:not_a_term` (logged at debug), every call waiting on it was told `:interrupted`, and every cast not yet acknowledged was handed back. With two builds deployed at different times, a runner on the older build would reconnect in a loop. Now each message and each reply travels as bytes of its own inside its frame, and only that one fails:

| The older side is sent | Was | Now |
|---|---|---|
| a call `{:refund, order}`, `:refund` never loaded there | the connection closed | the caller gets `{:error, :not_understood}`, as for a call with no clause |
| a cast naming such an atom | the connection closed, casts handed back | dropped and acknowledged in its turn, a `[:tether, :refused]` event with reason `:undecodable` |
| a reply naming such an atom | the connection closed, the caller told `:interrupted` | the caller gets `{:error, :reply_not_understood}`: the call ran, and only its answer is lost |
| a hello naming such an atom | refused `:not_a_term`, the client retrying at debug | the same refusal; the client warns, once, that the server is the older |

Nothing to change in the handlers. Code that matches on a call's result may want a clause for `{:error, :reply_not_understood}`, and a hello is safest with new values as strings: a hello is the one thing that can't fail alone, because nothing is up yet.

### 8. A refusal no redial fixes is a warning

A client refused for no version in common, another protocol, a proof or hello the server won't take, or a hello one side can't decode used to log each dial at debug. It now logs once, as a warning, which says what to do, and again only after it has been up. A listener with no version in common now says its own list, `{:refused, :no_common_version, versions}`, so the warning says which end is the older:

```text
tether: runner: could not connect: no version in common: this side speaks 1, the server speaks 2, 3. This side is the older: upgrade it, or the two will never connect.
```

## After revision 5: the next change to the wire

No build speaks a revision after 5 yet. When one does, it will speak 5 as well, and this is what an upgrade looks like then. Each peer keeps the revision its connection picked (`revision:` in `Tether.info/1` and in telemetry), so `Tether.connections/2` shows which runners are still on the older one:

1. Upgrade either end first. The upgraded end says it speaks 5 and 6, the other says 5, and they go on at 5.
2. Upgrade the other end. Both say 5 and 6, and each connection made from then on is at 6.
3. A later release drops 5, once nothing that speaks only 5 is left running.

Nobody between the two ends can hold them at the older revision: both lists and the pick are in what each side proves, as the protocol's versions are.

If two ends ever share no revision (one was left behind past step 3), the client's dial fails as `{:no_common_revision, theirs, hint}` and it keeps dialing at its backoff. Its log says, once and as a warning, what to do:

```text
tether: runner: could not connect: no handshake revision in common: this side speaks 5, the server speaks 6, 7. This side is the older: upgrade it, or the two will never connect.
```

The listener counts it as a `[:tether, :refused]` event with the reason `:handshake`. The server still cannot send such a client a message of the application's own (Loopyard's `{:unwelcome, version}`): with no revision in common there is nothing to send it in. What it can tell is in that log line.

# From revision 2 to 4

## Both ends move together

The handshake's revision was 4 at the end of this move (it is 5 now, above). Up to revision 4 a peer on any other revision is refused at the hello with `:handshake`, and a client so refused keeps dialing at its backoff. Nothing else gets through: no call, no cast, not even a message telling it that it is out of date.

So an application that tells old clients to update *over Tether* can no longer do that across this change. Loopyard's server casts `{:unwelcome, version}` to a runner it finds too old; a runner still on revision 2 will never hear it. Before deploying the server, decide how a machine with an old runner finds out. Its log will say the handshake was refused, over and over.

Server and client usually pin Tether separately (Loopyard: `mix.exs` and `runner/mix.exs`). Change both pins in one commit.

## What refuses to start now

Each of these raises `ArgumentError` at start, with the reason, instead of misbehaving later.

| What | Was | Now |
|---|---|---|
| An option Tether doesn't know | ignored | refused, with the nearest name it does know |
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
- When a connection ends, whoever called `watch/1` is sent `{:tether, ref, {:unacknowledged, casts}}`, oldest first, before `{:tether, ref, :down}`. These may or may not have been handled. Tether does not send them again; an application that must not lose them does, and makes its handlers safe to run twice. A catch-all clause for `{:tether, _, _}` already swallows this message, which means losing those casts silently, as before.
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

`{:tether, ref, :replaced}` means a newer connection took this client's id. Since the change below, the client then stands by rather than stopping.

## What a call can answer

Loopyard makes no calls today. For when it does:

| Answer | The handler |
|---|---|
| `{:error, :disconnected}`, `:busy`, `{:invalid, _}` | did not run: nothing was sent |
| `{:error, :refused}`, `{:remote, :busy}`, `:not_understood` | did not run: the other side turned it away |
| `{:error, :timeout}`, `:interrupted` | may have run |
| `{:error, :raised}`, `:bad_reply` | ran, and failed |

A caller waiting when its peer is stopped is now answered, not left to see the peer exit.

## The listener is a supervisor

`Tether.Listener.start_link/1` still returns a pid that can be registered and given to `peers/1`, `whereis/2`, `address/1`, `broadcast/2` and `stop/1`. It is a supervisor now, so `:sys.get_state/1` on it shows nothing useful. Those functions answer `[]`, `nil` or `{:error, :disconnected}` for a listener that is gone; they no longer exit the caller.

A listener killed outright and restarted by its supervisor waits up to two seconds for its own remains to let go of the address.

## After upgrading, check

1. Both ends start. A refused option names itself in the error.
2. A client connects, and the listener shows it in `peers/1`.
3. Cut the link (stop the server, or the network): the client's watch says `:down`, then `:up` by itself, and the application's own resend, if it has one, runs.
4. Start a second client under the same id: the first is told `:replaced`, stays down while the second is up, and comes back up once the second is stopped.
5. An old client against the new server is refused, and says so in its log.
6. Attach to telemetry if it matters: `[:tether, :connection, :up | :down | :replaced]`, `[:tether, :refused]`, `[:tether, :cast, :unacknowledged]`, `[:tether, :handler, :failed | :timeout]`.

Limits and what happens at each are in [operations](operations.md).

## After revision 4: API changes (no wire change)

These change what an application writes, not what goes on the wire: a peer with them talked to one without them, both at handshake revision 4. Each row is old → new.

| Old | New | Why |
|---|---|---|
| A listener's options encrypted under a key the BEAM keeps (`Tether.Sealed`), so a child spec printed ciphertext | Gone. A child spec holds the options as given | A child spec that opened only in the BEAM that made it was a surprise, and the key took a `:global` lock |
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
| `transport: :ssl` (and `info(peer).link == :ssl`) | `transport: :tls` (`:tls`); `:ssl` is refused | It names the link (`Tether.Transport.TLS`), not Erlang's module. No alias: one name for one thing |
| `unencrypted: :network_encrypts` | `network_encrypts: true` | An option with one legal value; the claim is now the option's name, typed out like `anyone: true` |
| `authenticate_timeout: :infinity` | refused | An option that is a timeout never takes `:infinity`. `call/3` and `sync/2` still do: there only the caller waits |
| A bad option: `Tether.connect/1` and `Tether.listen/1` returned `{:error, {%ArgumentError{}, _}}` from the started process | They raise `ArgumentError` in the caller, before anything starts; so does building a child spec. A `secret:` given as a function is still checked as it is called, so a bad one is the start's `{:error, _}` | One schema (in `lib/tether/options.ex`), checked where the mistake was made. Each refusal names the key, why, and the nearest valid name; an old name says its new one |
| `role:` and `listener:` accepted from you | refused as unknown | They are Tether's own, set on the peers a listener starts |
| `Tether.Transport`'s `kind`; its `handshaking` and `handshaken` taking options | `kind` gone (`transport:` resolved, default `:tls`); the two take the frame cap in bytes | A link no longer reads a default the options already resolved |
| `Tether.connect/1` or `{Tether.Peer, opts}` in a supervisor | `{Tether.Client, opts}` as a child (`Tether.Client.start_link/1`, `child_spec/1`), called by its `name:` | Supervision is the front door: a connection is a child like any other. `Tether.connect/1` stays, a thin alias of `Tether.Client.start_link/1` for a script or a test |
| `Tether.listen/1` | `{Tether.Listener, opts}` as a child (`Tether.Listener.start_link/1`, `child_spec/1`) | As above. `Tether.listen/1` stays, a thin alias of `Tether.Listener.start_link/1` |
| The types `Tether.peer()` and `Tether.listener()` were `pid()` | `GenServer.server()` | A child is reached by its `name:` (an atom or `{:via, _, _}`), which `call/3`, `cast/2`, `broadcast/2` and `monitor/1` already took |
| A listener's registrar, peer supervisor and acceptor were fixed children | Added as it starts, the registrar `restart: :temporary, significant: true`; the listener ends when it does | So no supervisor keeps the options a literal secret was given in. Nothing an application calls changed |
| A listener whose listening socket closed stopped as `{:shutdown, {:not_accepting, reason}}` | It stops as `:shutdown`, and logs a warning with the reason | The listener is an ordinary supervisor ([#36](https://github.com/loopyard/hermetic/issues/36)): its acceptor is `significant`, and a supervisor that shuts itself down says `:shutdown`. A `:permanent` child, the default, is still started again |
| A listener's acceptor or peers' supervisor crashing stopped the listener | Each is started again by the listener, as any child is | As above. Only the registrar, which holds the listening socket, ends the listener |
| `Tether.peers/1`, `whereis/2`, `port/1` asked the listener's registrar | They read the `Tether.Listeners` registry: they answer while the listener is busy, and `port/1` answers until its registrar has stopped | As above. A peer can be named `{:via, Tether.Listener, {listener, id}}` |
| `:ok = Tether.monitor(peer)`, then `{:tether, pid_or_name, event}` | `ref = Tether.watch(peer)`, then `{:tether, ref, event}`; match on `ref` | The old message carried the name for a peer that wasn't running and the pid for one that was, so matching on either worked only sometimes. A reference, as `Process.monitor/1` gives |
| A monitor could not be undone | `Tether.unwatch(ref)`, which also takes the watch's messages out of the mailbox | What can be started can be stopped |
| `monitor/1` twice sent everything twice | Each `watch/1` is its own reference; within one, a status comes only when it changes (`:down` never twice in a row) | |
| A peer killed outright said nothing to its monitors | Its watchers hear `:down` | The watch monitors the peer itself; nothing of a killed peer's runs to say so |
| A monitor was lost when the client's supervisor restarted it | A watch by name goes on with the new process: `:up` comes again when it connects | The README promised it, and it wasn't so |
| `Tether.port(listener)` | `Tether.address(listener)`; the same answer (a port, a `:local` path or a `:memory` address, or nil) | It is not always a port |
| `Tether.info(peer)`: the map, `%{status: :down}` for a peer not running, `%{status: :unresponsive}` for a busy one | `{:ok, info}`, `{:error, :disconnected}` or `{:error, :timeout}`. A running peer that isn't connected is still `{:ok, %{status: :down}}` | One shape: two maps with different keys made `info.link` crash on one of them |
| `Tether.cast(peer, message)` waited for a busy peer 5 s, fixed | `Tether.cast(peer, message, timeout)`; the default is still 5,000 ms | A hidden limit |
| A bad timeout: `call/3` answered `{:error, {:invalid, :timeout}}`, `sync/2` raised `FunctionClauseError` | `call/3`, `cast/3` and `sync/2` all raise `ArgumentError` | It is a mistake in the code, not something the network did |
| `{:error, :busy}` from `call/3`, whichever side was full | `{:error, :busy}`: this side was full and sent nothing. `{:error, {:remote, :busy}}`: the other side said its `max_calls` were running and it did not run the call. A clause matching `{:error, :busy}` no longer sees the second | "Nothing was sent" was the untrusted peer's word in the second case. The wire is unchanged: it still sends `{:fail, ref, :busy}` |
| `Tether.stop/1` swallowed every exit | `:ok` for a process not running or one that ended in order meanwhile (`:normal`, `:shutdown`); it exits if the process crashed while stopping, or was killed | A crash in a stop was hidden |
| `Tether.Peer`, `Peer.Core`, `Calls`, `Casts`, `Codec`, `Canonical`, `Handshake`, `Outbox`, `Running`, `Backoff`, `Listener.Registry`, `Listener.Admission` in the docs | Internal (`@moduledoc false`): still there, no longer documented or promised | A published module is a promise. Code that calls one of them directly should stop |

A name no process has still answers `{:error, :disconnected}` from `call/3`, `cast/3` and `sync/2`, as a client being restarted does, so a misspelt name is a call that never works. Check the names in a test.

To find Loopyard's uses: `Tether.monitor(`, `{:tether, ` in `handle_info` and `receive`, `Tether.port(`, `Tether.info(`, and any `{:error, :busy}` after a `call`.
