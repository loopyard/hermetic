# Tether

Tether lets two Elixir applications call and cast in either direction over one connection. A shop behind a firewall can dial headquarters, then headquarters can push price changes back over the same socket. Neither BEAM joins the other's cluster.

Each application supervises its end of the connection and implements a `Tether.Handler`. The caller sends a term such as `{:charge, card, 450}`. The receiver chooses which function runs by matching on that term.

**Calls run concurrently.** Each call gets its own process. Casts run one at a time per connection, in order. Keep shared state in a process or database you own. The [coffee shop example](https://github.com/loopyard/tether/blob/main/examples/coffee.exs) uses an Agent to update balances atomically.

## Install

With Elixir 1.17+ and OTP 27+, add Tether to both applications. CI tests Elixir 1.20 on OTP 29. Until the first Hex release, pin the same commit on both sides.

```elixir
defp deps do
  [{:tether, github: "loopyard/tether", ref: "48aba10b4e201ca857b901e6f73396bcf7a8aa46"}]
end
```

To try both ends locally, run `elixir examples/coffee.exs` from the Tether checkout.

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

The shop has a handler too, for the one message headquarters sends it. `Tether.Client.start_link/1` returns before the connection is up. The client dials in the background and reconnects with backoff. Here `till` is the local process that receives price changes.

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
  {:ok, {:approved, balance}} when is_integer(balance) and balance >= 0 -> receipt(balance)
  {:ok, {:declined, reason}} when reason in [:not_enough, :no_such_card] -> decline(reason)
  {:ok, _} -> check_charge(card, :unexpected_reply)
  {:error, reason} when reason in [:disconnected, :busy] -> take_cash()
  {:error, reason} -> check_charge(card, reason)
end

# At headquarters, count how many local writers accepted the update.
{:ok, queued} = Tether.broadcast(Coffee.Shops, {:price, "latte", 525})
```

### The Wi-Fi drops

If the client was already offline, the charge never left the shop. If the connection dropped while the shop waited for a reply, headquarters may already have debited the card. Check the transaction before taking another payment. In a real till, include a unique sale ID and record it alongside the debit so you can look it up after a disconnect.

A watch reports the current state immediately and then each change. Register it once in the process that needs the updates.

```elixir
ref = Tether.watch(Coffee.HQ)

receive do
  {:tether, ^ref, :up} -> IO.puts("headquarters is online")
  {:tether, ^ref, :down} -> IO.puts("headquarters is offline")
  {:tether, ^ref, :replaced} -> IO.puts("another client claimed this shop ID")
end
```

If the client process crashes, the shop's supervisor restarts it like any other child, and a watch made by name carries on with the new one.

## When is it safe to retry a call?

`Tether.call/3` waits five seconds by default and never retries. For a charge, the important distinction is whether the receiver could have changed the balance.

| Result | What the shop knows |
|---|---|
| `{:ok, reply}` | Headquarters replied. Check the reply for approval or decline. |
| `{:error, :disconnected}` or `{:error, :busy}` | The client never sent the charge. It is safe to retry. |
| `{:error, {:invalid, reason}}` | Local validation failed. Fix the message before retrying. |
| `{:error, :timeout}` or `{:error, :interrupted}` | The outcome is unknown. A timeout can happen before sending or after the debit. |
| `{:error, {:remote, :busy}}`, `{:error, :not_understood}` or `{:error, :refused}` | The receiver reports it declined to run the request. |
| `{:error, :raised}`, `{:error, :failed}`, `{:error, :bad_reply}` or `{:error, :reply_not_understood}` | Processing or decoding the reply failed. The debit may have happened. |

## What a cast acknowledgement means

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

`Tether.cast/3` returns `:ok` when the local writer accepts the message. If the window of outstanding casts is full, it returns `{:error, :busy}`.

`Tether.sync/2` waits for the receiver to acknowledge all earlier casts on the connection. **An acknowledgement tells you how far the receiver got.** It also acknowledges a cast it dropped because no clause matched or whose handler raised. Use a call when you need to know whether a price change succeeded.

If the link drops, watchers get `{:tether, ref, {:unacknowledged, casts}}` before `:down` when casts are outstanding. A lost acknowledgement can put a price change in that list even if the shop applied it.

## Calling from Erlang

An Erlang supervisor can use the child specs from `'Elixir.Tether.Listener'` and `'Elixir.Tether.Client'` directly. The [Erlang example](https://github.com/loopyard/tether/blob/main/examples/tether_ping.erl) implements `-behaviour('Elixir.Tether.Handler').` and calls `'Elixir.Tether':call(ping_client, {ping, 42}, 1000)`. The application still needs the Elixir runtime.

Try it in `iex -S mix` from this checkout. Both endpoints run in memory.

```iex
iex> c("examples/tether_ping.erl")
[:tether_ping]
iex> :tether_ping.run()
{:ok, {:pong, 42}}
```

## This is not distributed Erlang

Distributed Erlang gives connected nodes the power to run code on one another. Tether exposes only the messages your handlers accept. It uses an ordinary socket and leaves [the node list](https://github.com/loopyard/tether/blob/main/test/not_distribution_test.exs) alone.

| | Distributed Erlang | Tether |
|---|---|---|
| What the other side can do | Anything: call any function, spawn, load code | Send plain data to the clauses you wrote |
| What crosses | Any term: pids, references, funs | Plain data: binaries, numbers, existing atoms, lists, tuples and maps |
| Who picks the code that runs | The caller, by module and function | You: one handler module per side |
| Trust | One cookie, total | A shared secret or a certificate, then only your clauses |
| When the link drops | `:nodedown`; what was in flight is gone | In-flight calls can have unknown outcomes. Watchers get unacknowledged casts. |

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

With a secret, the listener generates its own TLS certificate at startup, and each end proves it holds the secret with a proof tied to that one TLS session, so nobody in the middle can relay it. The secret itself is never sent.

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

Casts are handled one at a time, in order. Calls each run as soon as they arrive. So a call right after a cast can see the state from before the cast. To order them on one connection, wait for `Tether.sync/2` before calling.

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
