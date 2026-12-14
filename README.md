# Hermetic

Call, cast and monitor between Elixir applications that don't trust each other.

Two Elixir applications need to talk, and one of them runs somewhere you don't control: a customer's machine, an edge box, a partner's server. Distributed Erlang is out, because connecting two nodes gives each full control of the other. What's left is usually HTTP and JSON, with the retries, the heartbeats and the validation written by hand.

Hermetic is a library for that gap. The two applications share one TCP or TLS socket and a contract that lists every message either side may send. Anything else is refused before your code sees it. On your side of the socket it feels like OTP: a call with a timeout, a cast, a monitor. When the network fails, it tells you what it knows: this call never left, this one may have run, these casts were never acknowledged.

## An example

A chain of coffee shops. Each shop has a small computer in the back office, on the shop's Wi-Fi, that runs the tills. Headquarters keeps the gift card balances and the menu. The shop asks headquarters to charge a card; headquarters tells every shop when a price changes.

```elixir
# One contract, shared by both sides. This is the seal.
defmodule Coffee.Protocol do
  use Hermetic.Contract

  hello [shop: {:string, max: 32}], from: :client

  call :charge, [card: {:string, max: 19}, cents: {:integer, min: 1, max: 50_000}],
    from: :client,
    reply: [approved: [balance: :integer], declined: [reason: {:one_of, [:no_such_card, :not_enough]}]]

  cast :price, [item: {:string, max: 32}, cents: {:integer, min: 0, max: 10_000}], from: :server
end
```

```elixir
# Headquarters listens, and says which function answers what.
defmodule Coffee.Headquarters do
  use Hermetic.Router, contract: Coffee.Protocol, role: :server

  call :charge, GiftCards, :charge     # GiftCards.charge(card, cents)
end

{:ok, headquarters} =
  Hermetic.listen(contract: Coffee.Protocol, router: Coffee.Headquarters, port: 4100,
    transport: :ssl, socket: [certfile: "hq.pem", keyfile: "hq.key"],
    secret: secret, authenticate: fn hello -> {:ok, hello.shop} end)

Hermetic.broadcast(headquarters, {:price, "latte", 525})   # every shop, at once
```

```elixir
# A shop dials, and gets Erlang back: call, cast, monitor.
{:ok, hq} =
  Hermetic.connect(contract: Coffee.Protocol, router: Coffee.Shop,
    host: "hq.example", port: 4100, transport: :ssl, socket: [cacertfile: "ca.pem"],
    secret: secret, hello: %{shop: "Main Street"})

case Hermetic.call(hq, {:charge, card, 450}) do
  {:ok, {:approved, balance}} -> receipt(balance)
  {:ok, {:declined, reason}} -> decline(reason)
  {:error, _} -> take_cash()   # the Wi-Fi is down, or headquarters is
end

Hermetic.monitor(hq)   # {:hermetic, pid, :up}, then each change
```

Your modules stay plain Elixir. They never see a socket, a frame, or a message the contract doesn't allow. `elixir examples/coffee.exs` runs both sides in one script, including headquarters restarting while the shop carries on.

## This is not distributed Erlang

There is no such thing as an untrusted node. Connect two nodes, by hand or with libcluster, and each can `:erpc.call/4` any function on the other, spawn on it, load code into it and read every process it has. Horde, `:pg` and `:global` all sit on that same connection, and no setting takes any of it away.

So Hermetic doesn't connect them. There is no `Node.connect/1`, no cookie, no EPMD and no distribution port. `Node.list/0` is `[]` on both sides before and after, and neither BEAM has to be a named node ([a test](test/not_distribution_test.exs) holds it to that). The link is an ordinary socket with its own framing and handshake, nearer in kind to a Phoenix Channel or a gRPC stream than to the distribution protocol.

| | Distributed Erlang | Hermetic |
|---|---|---|
| What the other side can do | Anything: call any function, spawn, load code | Send the messages one contract lists, within the sizes it lists |
| What crosses | Any term, including pids, references and funs | Plain data, decoded with `[:safe]` and checked before your code runs |
| Who picks the function that runs | The caller, by module and function name | You, at compile time, in a router. The wire carries a message name, never a module |
| What you hold | A pid on another node | A local process that stands for the connection |
| Trust | One cookie, total | A contract, plus proof of a shared secret or a certificate |
| When the link drops | `:nodedown`; messages in flight are gone | Each call says whether it left; unacknowledged casts are handed back |

You give up what makes a cluster a cluster. No pid of theirs reaches you, so you can monitor the connection but not one of their processes. There are no process groups, no global registry and no location transparency. Those are the powers a peer you don't trust must not have.

The two work together. Use distribution inside a cluster of machines you own, and Hermetic at its edge, on the socket to a machine you don't.

## What you get

**A contract.** Messages, their fields and types, which side may send each, and the replies a call may get. Both sides share it. It is only description, so no code crosses the wire.

**A check on every frame.** Each frame is decoded with `[:safe]`, so a peer can't create atoms, then checked against the contract. A wrong type, an oversized field, an extra field, a pid, a reference or a function is refused before your code runs. A refused call is answered `{:error, :refused}`, a refused cast is dropped and logged, and the connection stays up. A frame that isn't a term at all closes it.

**A router.** Which function answers which message, checked when it compiles. A message with no route, a route for a message this side sends, or a route to a function that doesn't exist is a compile error.

**Calls that say what happened.** `call/3` returns `{:ok, reply}` or `{:error, reason}`, and the reason says what you can know. `:disconnected` means the call never left, so asking again is safe. `:interrupted` and `:timeout` mean it was sent and may have run. `:refused` means the other side's contract turned it down.

**Casts that are accounted for.** Casts arrive in order with none skipped, and the other side acknowledges each one once its handler has run. The receiver sets how many may be outstanding, and past that `cast/2` returns `{:error, :busy}` instead of queueing without limit. If the connection ends, you are handed every cast that was not acknowledged.

**A network that's allowed to fail.** Frames have a size cap. Heartbeats run both ways, so silence is noticed. Clients reconnect with backoff and jitter. Handlers run in their own processes, with a limit, so one slow answer doesn't block the next. When two connections claim the same identity, the newest wins.

**Contracts without version numbers.** A contract is identified by its shape: every message, field, type and size. When two peers' shapes differ, they speak the messages both describe alike, and sending one the other side doesn't share fails before anything is sent. So a contract can grow while old peers are still out there. [docs/evolving.md](docs/evolving.md) says how to change one safely.

## Which link for which distance

The contract, the checks and `call`, `cast` and `monitor` are the same whatever carries them. What changes with distance is the transport, and what keeps it private.

- **Two programs on one machine:** `transport: :local, path: "..."`, a Unix socket. Not encrypted; the operating system keeps it private, so the listener refuses a folder anyone but its owner can open, and the socket file is the owner's alone.
- **Two machines, LAN included:** `transport: :ssl`, TLS 1.3 only. Always encrypted.
- **Plain `:tcp`:** loopback only, which is where a TCP listener binds unless `ip:` says otherwise (an address in `socket:` is refused, so the rule always sees it). Off loopback it's refused unless you say `unencrypted: :network_encrypts`, a claim that the network encrypts already (WireGuard; Fly's private network). Nobody ends up sending plaintext across a network by accident.
- **One program:** call the function. If you want the contract's boundary anyway (a part that may move to its own machine, or tests without sockets), `transport: :memory, address: ...` runs the whole stack in one BEAM. That trusts the BEAM: nothing stops either side reaching around the contract.

A transport is a behaviour, so you can write your own and pass the module as `transport:`. [docs/stack.md](docs/stack.md) has the layers.

## Who is on the other end

Both sides can prove they hold a shared secret (`secret:`) without sending it, the server first, before anything else is said. Then each side's `authenticate:` function decides whether to accept the other and what to call it.

A shared secret can't tell one client from another, since they all hold the same one. For that, use mutual TLS: an `authenticate:` function that takes two arguments is also given the certificate the other side presented, so identity comes from the certificate and not from a name the peer chose to say.

Hermetic does not yet help you run the certificates: making an authority, issuing one per node, rotating and revoking them. Use your own tooling for now, such as smallstep's `step-ca`.

Today Hermetic runs between Loopyard's relays and its main server on Fly.io's private network, over plain TCP with `unencrypted: :network_encrypts`, because Fly encrypts that network with WireGuard.

## Sharp edges

**Plain TCP is not encrypted.** The secret proves who answered when the connection opened. Someone on the path can still read everything after, and take over the connection. Only claim `:network_encrypts` when it is true.

**One secret is one identity.** Every client holding the secret is equally trusted and names itself in its hello. Any of them can claim another's name and, since the newest connection wins, push it off. Unless you identify peers by certificate, treat everyone with the secret as one principal. RFC 9257 says the same of any key shared by a group.

**A cast is acknowledged, not resent.** `cast/2` returns `:ok` when the cast is written; `sync/2` waits until everything sent has been acknowledged. A cast handed back as unacknowledged may still have been handled, because the acknowledgement can be the thing that was lost. Hermetic does not send it again for you. A cast to a peer that is down returns `{:error, :disconnected}` and is not kept for later. Anything that must arrive needs a way to catch up.

**Fields are positional.** A message is a tuple, and a handler gets the fields as arguments in contract order. Two fields of the same type in the wrong order compile and run.

**You learn a message isn't shared when you send it.** A message only one side describes fails with `{:error, :not_shared}`. Keep the contract in a package both applications depend on, and test the messages you rely on ([docs/evolving.md](docs/evolving.md) has a lock-file test).

**A peer is one process.** Every call and cast to it, and every frame from it, goes through one GenServer. Handlers run elsewhere, but a busy link is bounded by that process.

**Idle connections can fill a listener.** It accepts up to `max_peers` connections, counting ones still in the handshake, and each handshake step may take 5 s.

**A refused message is logged.** A peer that keeps sending messages the contract doesn't allow fills your logs as well as being refused.

**One secret at a time.** Rotating it means every client and the server change together.

## How we know it works

[docs/spec.md](docs/spec.md) lists each guarantee and the test or proof behind it. Besides the tests, Lean proofs cover the encoding and the cast rules, TLA+ models cover the call and cast protocols under loss and reconnects, and a Tamarin model covers the handshake. CI runs all of them. [docs/testing.md](docs/testing.md) says what each layer covers and what none of them does, and [docs/security.md](docs/security.md) says what Hermetic protects against.

## Prior art

Little here is new. The contract checker on a connection is Joe Armstrong's UBF (2002). The link, where calls and one-way sends arrive in order or the stream breaks and tells you, is Liskov and Shrira's call-streams (1988). Acknowledging a cast once it is handled, and not when it arrives, follows Saltzer, Reed and Clark's end-to-end argument (1984). The window on casts is AMQP 1.0's credit. [docs/prior-art.md](docs/prior-art.md) has the rest: what we looked at first (Partisan, gen_rpc, gRPC, MQTT, Phoenix Channels) and why the earlier attempts didn't last.

## Status

Early, and in production between two of Loopyard's applications. Not yet published to Hex.

Next: tooling for per-node certificates, casts resent across connections for messages that must not be lost, a WebSocket transport, and a lock file that fails the build when a published contract stops sharing a message.
