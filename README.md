# Tether

**Call and cast between two Elixir applications that don't trust each other.**

Two Elixir applications need to talk, and one of them runs somewhere you don't control: a customer's machine, an edge box, a partner's server. Distributed Erlang is out, because a connected node can run any code on the other. What's left is usually HTTP and JSON, with the retries, heartbeats and validation written by hand.

Tether is a library for that. The two sides share one socket and the name of a protocol. Each side answers only the messages it has a function clause for, and only plain data crosses. On your side it feels like OTP: a supervised process you `call` and `cast` by name, and `watch` for ups and downs. When the network fails, every call tells you what it knows: it never left, it may have run, or it was answered.

## Install

Not on Hex yet. Take it from GitHub in both applications, at the same commit:

```elixir
def deps do
  [{:tether, github: "loopyard/tether", ref: "<commit>"}]
end
```

It needs OTP 27 or later.

## An example: coffee shops and headquarters

Headquarters keeps gift card balances and sets prices. Each shop runs your Elixir application on a computer in the back, on Wi-Fi that drops. A shop asks headquarters to charge a card. Headquarters tells every shop when a price changes.

### Headquarters answers in a handler

A handler is a module with a clause for each message the other side may send, matched the way a `GenServer`'s are. The guards are the checks. A card longer than 19 bytes or a charge over $500 matches no clause, and the shop gets `{:error, :not_understood}` without any of headquarters' code running.

```elixir
defmodule Coffee.Headquarters do
  @behaviour Tether.Handler

  @impl true
  def handle_call({:charge, card, cents}, peer)
      when is_binary(card) and byte_size(card) <= 19 and cents in 1..50_000 do
    Coffee.GiftCards.charge(card, cents, peer)
  end
end
```

### Headquarters listens, under its supervisor

```elixir
children = [
  {Tether.Listener,
   name: Coffee.Shops,
   protocol: "coffee",
   versions: [1],
   handler: Coffee.Headquarters,
   port: 4100,
   secret: {System, :fetch_env!, ["COFFEE_SECRET"]},
   authenticate: fn
     %{shop: shop} when is_binary(shop) and byte_size(shop) <= 32 -> {:ok, shop}
     _ -> {:error, :unauthorized}
   end}
]
```

The secret is read when the listener starts, so it never sits in the child spec. `authenticate:` runs once a shop has proved it holds the secret, and what it returns is `peer.id` in the handler.

### Each shop dials in, under its supervisor

The shop has a handler too, for the one message headquarters sends it. The client is a child that dials, stays connected, reconnects with backoff, and is called by name.

```elixir
defmodule Coffee.Shop do
  @behaviour Tether.Handler

  @impl true
  def handle_cast({:price, item, cents}, peer) when is_binary(item) and cents in 0..10_000 do
    send(peer.assigns.till, {:price, item, cents})
  end
end

children = [
  {Tether.Client,
   name: Coffee.HQ,
   protocol: "coffee",
   versions: [1],
   handler: Coffee.Shop,
   host: "hq.example",
   port: 4100,
   secret: {System, :fetch_env!, ["COFFEE_SECRET"]},
   hello: %{shop: "Main Street"},
   assigns: %{till: till}}
]
```

### The shop calls, headquarters broadcasts

```elixir
# In the shop
case Tether.call(Coffee.HQ, {:charge, card, 450}) do
  {:ok, {:approved, balance}} -> receipt(balance)
  {:ok, {:declined, reason}} -> decline(reason)
  {:error, _} -> take_cash()
end

# In headquarters: every connected shop gets it
Tether.broadcast(Coffee.Shops, {:price, "latte", 525})
```

### The Wi-Fi drops

The call returns an error and the shop takes cash. The client reconnects by itself, and a watch says when:

```elixir
ref = Tether.watch(Coffee.HQ)

receive do
  {:tether, ^ref, :up} -> IO.puts("headquarters is back")
end
```

If the client process crashes, the shop's supervisor restarts it like any other child, and a watch made by name carries on with the new one.

`elixir examples/coffee.exs` runs both sides in one script. What the shop and headquarters print, without the log lines:

```
shop: connected to headquarters
shop: a latte, $4.50: {:ok, {:approved, 1550}}
shop: a bag of beans, $18: {:ok, {:declined, :not_enough}}
shop: a card nobody issued: {:ok, {:declined, :no_such_card}}
shop: a refund, which nobody wrote: {:error, :not_understood}
headquarters: lattes are $5.25 from now on
shop: told latte is now $5.25, at once
headquarters: restarting
shop: headquarters is gone
shop: a charge meanwhile: {:error, :disconnected} (take cash)
shop: headquarters is back, by itself
shop: a latte, $5.25: {:ok, {:approved, 1025}}
```

## A call tells you whether it ran

| What happened | `Tether.call/3` returns | Safe to try again? |
|---|---|---|
| Answered | `{:ok, reply}` | |
| Never sent | `{:error, :disconnected}` or `{:error, :busy}` | Yes |
| Sent, then the connection dropped | `{:error, :interrupted}` | It may have run |
| Sent, no answer in time | `{:error, :timeout}` | It may have run |
| No clause matched on the other side | `{:error, :not_understood}` | No: it didn't run |
| Not plain data, refused there | `{:error, :refused}` | No |
| The other side was at its limit | `{:error, {:remote, :busy}}` | Yes, if you take its word |

Tether never retries a call for you. Whether running twice is safe is something only your code knows.

## A cast is acknowledged, or handed back

```
 sender                     receiver
   │── cast 1 ─────────────►│ handled
   │── cast 2 ─────────────►│ handled
   │◄──────────── ack 2 ────│
   │── cast 3 ─────────────►│
   ✕  the connection drops
   │
   └─ handed back: [cast 3]
```

Casts are handled in order, and acknowledged once the handler has run. The receiver sets how many may be outstanding; past that, `cast/3` returns `{:error, :busy}` rather than queueing without limit. If the connection drops, every watcher gets `{:tether, ref, {:unacknowledged, casts}}` with the casts that weren't acknowledged. Sending them again is your call, because the acknowledgement may be what got lost.

## This is not distributed Erlang

There is no such thing as an untrusted node. Once two nodes connect, each can `:erpc.call/4` any function on the other, spawn there, and load code. No setting takes that away.

Tether doesn't connect nodes. There's no cookie, no EPMD and no distribution port, and `Node.list/0` stays `[]` on both sides ([a test](test/not_distribution_test.exs) holds it to that). The link is an ordinary socket with its own framing and handshake, closer to a Phoenix Channel than to the distribution protocol.

| | Distributed Erlang | Tether |
|---|---|---|
| What the other side can do | Anything: call any function, spawn, load code | Send plain data to the clauses you wrote |
| What crosses | Any term: pids, references, funs | Plain data: binaries, numbers, existing atoms, lists, tuples and maps |
| Who picks the code that runs | The caller, by module and function | You: one handler module per side |
| Trust | One cookie, total | A shared secret or a certificate, then only your clauses |
| When the link drops | `:nodedown`; what was in flight is gone | Each call says whether it ran; unacknowledged casts are handed back |

You give up what makes a cluster a cluster: remote pids, process groups, a global registry. Those are exactly the powers an untrusted peer must not have. Use distribution inside a cluster you own, and Tether at its edge.

## Links

The handler, `call`, `cast` and `watch` work the same over all of them.

| Between | `transport:` | What keeps it private |
|---|---|---|
| Two machines | `:tls` (the default) | TLS 1.3 |
| Two programs on one machine | `:local` | A Unix socket in a folder only its owner can open |
| A network that already encrypts | `:tcp` with `network_encrypts: true` | The network (WireGuard, Fly's private network), on your word |
| One BEAM, in tests | `:memory` | Nothing |

Plain TCP off loopback is refused unless you say the network encrypts, so nobody sends plaintext across a network by accident.

### A shared secret, or a certificate per machine

With a secret, TLS needs no certificates. The listener makes its own at start, and each end proves it holds the secret with a proof tied to that one TLS session, so nobody in the middle can relay it. The secret itself is never sent.

A secret can't tell machines apart, since they all hold the same one. When that matters, `Tether.Authority` issues each machine its own certificate from a root you keep, and `authenticate:` gets the name in it. Clients pin the server's name, and server certificates last 30 days. [docs/operations.md](docs/operations.md) covers issuing, renewing and revoking them, and rotating a secret without downtime.

## Changing a protocol

Each side says the versions it speaks, `versions: [1, 2]`, and the two use the highest they share. Your handler sees it as `peer.version` and can match on it. The handshake proves both sides saw the same lists, so nobody on the path can push them down to an older version. Wire revisions are negotiated the same way, so a future Tether can roll out one side at a time.

A new message on one side needs no version bump. The older side answers `{:error, :not_understood}`, even when the message names an atom it has never loaded. [docs/evolving.md](docs/evolving.md) says when to add a clause and when to add a version.

## Limits

Every message is held whole in memory on both sides, up to `max_frame_bytes` (1 MB by default, and you can raise it). A bigger one is refused in the caller before anything is sent. Messages over 64 KB go in parts, so a big one doesn't hold up the small calls behind it. Calls, casts, queues and a whole listener's memory each have a byte cap, and past a cap you get `:busy` rather than unbounded growth.

For files, send a URL or open a socket of their own. [docs/limits.md](docs/limits.md) lists every bound, its default, what happens at it, and the sizes that work in practice.

## Sharp edges

### Your guards are the only field checks

A message that reaches a clause is plain data and nothing more. Tether doesn't know that `card` should be a short string. A clause without guards will accept any binary, up to the frame limit. Guard every clause, check `authenticate:`'s hello, and treat replies as input.

### A cast is never resent for you

Cast while the connection is down and you get `{:error, :disconnected}`. Nothing is queued for later. If a message must arrive, resend it after reconnecting and make its handler safe to run twice, or have each side ask for the other's current state when they reconnect.

### A call can overtake a cast sent before it

Casts are handled one at a time, in order. Calls each run as soon as they arrive. So a call right after a cast can see the state from before the cast. When that matters, `Tether.sync/2` waits until every cast sent so far has been handled.

### A shared secret is one shared identity

Every machine holding the secret is equally trusted and names itself in its hello. One can claim another's name, and since the newest connection for a name wins, push it off. Use certificates when machines must be told apart.

## How it's checked

| Check | What it covers |
|---|---|
| Tests and property tests | Every guarantee in [docs/spec.md](docs/spec.md), over real sockets, a proxy that drops, delays and cuts, two BEAMs running different code, and a deterministic simulation of bad networks |
| Lean proofs | The pure rules a connection runs by (casts, waiting calls, handlers, the send queue, the listener's registry, backoff) and the plain-data check, read from the Elixir source |
| TLA+ models | Calls and casts under loss, reconnects and crashes; the model's traces are replayed through the real code, and deliberately broken copies must be caught |
| Tamarin model | The handshake against an attacker who controls the network: secrets, rotation, certificates, no downgrade; tied to the code by test vectors |
| Dialyzer | Types |

CI runs all of it. [docs/testing.md](docs/testing.md) says what each check covers and what none of them do, and [docs/security.md](docs/security.md) what Tether protects against. No one outside the project has reviewed its security.

## Status

Early, and used in production by [Loopyard](https://loopyard.ai): since December 2026 its relays and loopyard.ai talk over handshake revision 5, the current one. It was called Hermetic until it was renamed before its first Hex release; nothing on the wire changed. It isn't on Hex yet, and `Tether.Authority` is experimental. Changes are in the [changelog](CHANGELOG.md), and [docs/upgrading.md](https://github.com/loopyard/tether/blob/main/docs/upgrading.md) covers moving between commits.

[docs/why.md](docs/why.md) compares Tether with distributed Erlang, Partisan, gen_rpc, HTTP, gRPC, MQTT, ZeroMQ and Phoenix Channels, and traces the ideas it borrows back to Argus, UBF and the end-to-end argument.

Contributing? Start with [AGENTS.md](https://github.com/loopyard/tether/blob/main/AGENTS.md): the layers, the design rules, and how the proofs stay tied to the code.
