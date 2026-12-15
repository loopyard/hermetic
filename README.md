# Hermetic

**Erlang's messaging, for applications that don't trust each other.**

## Install

It is not on Hex yet. Until it is, take it from GitHub, in both applications:

```elixir
def deps do
  [{:hermetic, github: "loopyard/hermetic", ref: "<commit>"}]
end
```

Pin the same commit at both ends: two peers on different handshake revisions refuse each other. It needs OTP 27 or later.

Two Elixir applications need to talk, and one of them runs somewhere you don't control: a customer's machine, an edge box, a partner's server. Distributed Erlang is out, because connecting two nodes gives each full control of the other. What's left is usually HTTP and JSON, with the retries, the heartbeats and the validation written by hand.

Hermetic is a library for that gap. The two applications share one TCP or TLS socket and a contract that lists every message either side may send. Anything else is refused before your code sees it. On your side of the socket it feels like OTP: a call with a timeout, a cast, a watch on the connection. When the network fails, it tells you what it knows: this call never left, this one may have run, these casts were never acknowledged.

## The problem: machines you half trust, on networks that drop

Hermetic was written for [Loopyard](https://loopyard.ai). Loopyard has one server that is the control plane, and a small agent you install on every other machine you want it to use. Each agent dials back to the server and stays connected.

```
            Loopyard server
          (the control plane)
            ▲       ▲       ▲
            │       │       │
   Wi-Fi    │       │       │   internet
            │       │       │
         agent    agent    agent
        a laptop  a Mac    a rented
       on the LAN at home   server
```

Those machines are trusted to do their job, not to reach into the server's memory, which is what joining them to an Erlang cluster would allow. They also come and go. A laptop sleeps, the Wi-Fi drops, a machine crashes halfway through a job. Some are across the internet, so the link has to be encrypted and each end has to prove who it is.

So the server and an agent need three things from the link: only agreed messages get through, both ends always know whether the other is there, and when a message might not have arrived, the sender is told.

## What it looks like

Say you run a chain of coffee shops. Headquarters keeps the gift card balances and sets the prices. Every shop runs your Elixir application on a computer in the back, on the shop's Wi-Fi, which drops out and which you don't control. A shop needs to ask headquarters to charge a gift card. Headquarters needs to tell every shop when a price changes.

### 1. Both sides agree on a contract

The contract lists every message, who may send it, how big each field may be, and what may come back. Both applications depend on this one module.

```elixir
defmodule Coffee.Protocol do
  use Hermetic.Contract

  hello [shop: {:string, max: 32}], from: :client

  call :charge, [card: {:string, max: 19}, cents: {:integer, min: 1, max: 50_000}],
    from: :client,
    reply: [approved: [balance: :integer], declined: [reason: {:one_of, [:no_such_card, :not_enough]}]]

  cast :price, [item: {:string, max: 32}, cents: {:integer, min: 0, max: 10_000}], from: :server
end
```

### 2. Headquarters listens, under its supervisor

Its router says which function answers each message a shop may send. A shop can ask for `:charge` and nothing else, because no other function has a route. The listener is one more child in headquarters' supervision tree.

```elixir
defmodule Coffee.Headquarters do
  use Hermetic.Router, contract: Coffee.Protocol, role: :server

  call :charge, GiftCards, :charge     # GiftCards.charge(card, cents)
end

# In headquarters' application:
children = [
  {Hermetic.Listener,
   name: Coffee.Shops,
   contract: Coffee.Protocol,
   router: Coffee.Headquarters,
   port: 4100,
   secret: {System, :fetch_env!, ["COFFEE_SECRET"]},
   authenticate: fn hello -> {:ok, hello.shop} end}
]
```

The secret is given as `{module, function, arguments}`, so the child spec holds that and not the secret; the listener calls it when it starts.

### 3. Headquarters tells every shop

When a price changes, one line reaches every shop that is connected.

```elixir
Hermetic.broadcast(Coffee.Shops, {:price, "latte", 525})
```

### 4. Each shop dials in, under its supervisor, and calls

A shop has a router too, for the one message headquarters may send it. Its client is a child in the shop's supervision tree: it dials headquarters, stays connected, and is a process the shop calls like any other, by name.

```elixir
defmodule Coffee.Shop do
  use Hermetic.Router, contract: Coffee.Protocol, role: :client

  cast :price, Menu, :price     # Menu.price(item, cents)
end

# In each shop's application:
children = [
  {Hermetic.Client,
   name: Coffee.HQ,
   contract: Coffee.Protocol,
   router: Coffee.Shop,
   host: "hq.example",
   port: 4100,
   secret: {System, :fetch_env!, ["COFFEE_SECRET"]},
   hello: %{shop: "Main Street"}}
]

# Anywhere in the shop's code:
case Hermetic.call(Coffee.HQ, {:charge, card, 450}) do
  {:ok, {:approved, balance}} -> receipt(balance)
  {:ok, {:declined, reason}} -> decline(reason)
  {:error, _} -> take_cash()
end
```

### 5. The Wi-Fi drops, and nothing breaks

The call returns an error and the shop takes cash. The connection comes back on its own, and a watch tells the shop when it does:

```elixir
ref = Hermetic.watch(Coffee.HQ)

receive do
  {:hermetic, ^ref, :up} -> IO.puts("headquarters is back")
end
```

If the client process itself dies, the shop's supervisor starts it again, like any other child, and the watch, made by name, goes on with the new one.

The connection is encrypted without being asked, and there are no certificates to issue: the secret both sides hold proves each end to the other. `GiftCards` and `Menu` are plain Elixir modules that never see a socket. `elixir examples/coffee.exs` runs both sides, each under its own supervisor, in one script.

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

You give up what makes a cluster a cluster. No pid of theirs reaches you, so you can watch the connection but not one of their processes. There are no process groups, no global registry and no location transparency. Those are the powers a peer you don't trust must not have.

The two work together. Use distribution inside a cluster of machines you own, and Hermetic at its edge, on the socket to a machine you don't.

## How it is built

Three parts, stacked. Each one only knows the one below it.

```
 your code      GiftCards.charge(card, cents)
 ────────────────────────────────────────────
 contract       what may be said, and by whom
 router         which function answers it
 ────────────────────────────────────────────
 connection     call, cast, watch
                handshake, heartbeats,
                reconnects, acknowledgements
 ────────────────────────────────────────────
 link           TLS, TCP, Unix socket, memory
```

The connection alone would carry any Erlang term, which is what makes distributed Erlang unsafe with a stranger. The contract is the list of what you agreed to accept, and it is why the other machine can't call whatever it likes. The contract code doesn't know about connections and the link doesn't know about contracts ([a test](test/layers_test.exs) holds the code to that), so either could be used without the other.

## What you get

### A contract both sides share

Messages, their fields and types, which side may send each, and the replies a call may get. Both sides share it. It is only description, so no code crosses the wire.

### Every frame is checked before your code runs

Each frame is decoded with `[:safe]`, so a peer can't create atoms, then checked against the contract. A wrong type, an oversized field, an extra field, a pid, a reference or a function is refused before your code runs. A refused call is answered `{:error, :refused}`, a refused cast is dropped and logged, and the connection stays up. A frame that isn't a term at all closes it.

```elixir
# The contract says: cents: {:integer, min: 1, max: 50_000}
Hermetic.call(Coffee.HQ, {:charge, card, 450})        # sent
Hermetic.call(Coffee.HQ, {:charge, card, 9_999_999})  # {:error, {:invalid, _}}, never sent
Hermetic.call(Coffee.HQ, {:charge, card, self()})     # {:error, {:invalid, _}}, never sent
# A peer that sends either one anyway, with its own client, is answered {:error, :refused}.
```

### Routes are checked when you compile

Which function answers which message, checked when it compiles. A message with no route, a route for a message this side sends, or the same message routed twice is a compile error at that route's line. A route to a function that doesn't exist is a warning at its line once the handler compiles, so `mix compile --warnings-as-errors` fails on it. The router doesn't depend on its handlers at compile time, so editing a handler never recompiles it.

```elixir
defmodule Coffee.Headquarters do
  use Hermetic.Router, contract: Coffee.Protocol, role: :server

  call :charge, GiftCards, :charge   # warning unless GiftCards.charge/2 exists
  call :refund, GiftCards, :refund   # compile error: the contract has no :refund
end
```

### A call tells you whether it left

| What happened | What `call/3` returns | Safe to ask again? |
|---|---|---|
| Answered | `{:ok, reply}` | |
| Never sent | `{:error, :disconnected}` | Yes |
| Sent, then the link dropped | `{:error, :interrupted}` | It may have run |
| Sent, no answer in time | `{:error, :timeout}` | It may have run |
| The other side turned it down | `{:error, :refused}` | No |
| The other side was running all the calls it takes | `{:error, {:remote, :busy}}` | Yes, if you take its word |

### A cast is acknowledged, or handed back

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

Casts arrive in order with none skipped, and the other side acknowledges each one once its handler has run. The receiver sets how many may be outstanding, and past that `cast/3` returns `{:error, :busy}` instead of queueing without limit. If the connection ends, you are handed every cast that was not acknowledged.

### The network is allowed to fail

Frames have a size cap. Heartbeats run both ways, so silence is noticed. Clients reconnect with backoff and jitter. Handlers run in their own processes, with a limit, so one slow answer doesn't block the next. When two connections claim the same identity, the newest wins.

### A contract changes without version numbers

A contract is identified by its shape: every message, field, type and size. When two peers' shapes differ, they speak the messages both describe alike, and sending one the other side doesn't share fails before anything is sent. So a contract can grow while old peers are still out there. [docs/evolving.md](docs/evolving.md) says how to change one safely.

## Pick the link by distance

The contract, the checks and `call`, `cast` and `watch` are the same whatever carries them.

| Between | `transport:` | What keeps it private |
|---|---|---|
| Two machines, LAN included | `:tls`, the default | TLS 1.3, always |
| Two programs on one machine | `:local` | A Unix socket in a folder only its owner can open |
| One machine, over a port | `:tcp` | Nothing, so it only binds loopback, and still needs a secret |
| A network that already encrypts | `:tcp` with `network_encrypts: true` | The network (WireGuard, Fly's private network); you are saying so |
| One BEAM, for tests | `:memory` | Nothing: it trusts the BEAM |

Plain TCP off loopback is refused unless you make that claim, so nobody sends plaintext across a network by accident. A transport is a behaviour, so you can write your own and pass the module as `transport:`. [docs/stack.md](docs/stack.md) has the layers.

## Encrypted without certificates

```
 client                         listener
   │                               │ makes its own certificate at start
   │◄──────── TLS 1.3 ────────────►│ (nobody checks it)
   │                               │
   │◄─ proof of the secret, over ──│ the listener proves first
   │   this one TLS session        │
   │── proof of the secret ───────►│
   │                               │
   │◄════ contract messages ══════►│
```

Unless you say otherwise the link is TLS 1.3, and it needs no certificates. The listener makes its own when it starts, and nobody checks it. What proves each end is the secret: both sides show they hold it without sending it, and each proof covers a value taken from that one TLS session, so someone sitting in the middle can't pass a proof along. Hermetic refuses to start on any link unless each end has a way to know the other: a secret, or certificates that are checked. To serve whoever connects, you have to say so with `anyone: true`.

## Or a certificate for each machine

A shared secret can't tell one machine from another, since they all hold the same one. When that matters, make one root and issue each machine its own certificate.

```
              root "coffee"
            ┌───────┼────────┐
          "hq"  "main-street" "airport"
         server    client      client
```

```elixir
authority = Hermetic.Authority.new("coffee")                 # once; keep its key safe
hq = Hermetic.Authority.issue(authority, "hq", :server)
shop = Hermetic.Authority.issue(authority, "main-street")    # one per machine

# headquarters' child
{Hermetic.Listener, identity: hq, authenticate: fn _hello, %{name: name} -> {:ok, name} end, ...}
# each shop's child
{Hermetic.Client, identity: shop, ...}
```

Each end shows its certificate, and the other accepts it only if the same root signed it. `authenticate:` is given the name in the certificate, which the machine can't change. A certificate issued to a client is refused as a server's, so one shop can't pose as headquarters to another.

Certificates don't expire unless you ask them to, so nothing stops working on a date nobody remembered. [docs/operations.md](docs/operations.md) covers the rest: storing them, taking one back, renewing one over its own connection, and changing the root or a secret with nothing stopping.

Plain TCP is still there for a network that already encrypts, and for watching the traffic on your own machine.

## Sharp edges

### Plain TCP is not encrypted

The secret proves who answered when the connection opened. Someone on the path can still read everything after, and take over the connection. Only claim `:network_encrypts` when it is true.

### One secret is one identity

With a shared secret, every machine that holds it is equally trusted and names itself. Any of them can claim another's name and, since the newest connection wins, push it off. If that matters, give each machine its own certificate.

### A cast is never sent again for you

Cast while the connection is down and you get `{:error, :disconnected}`. The message is dropped. Hermetic does not hold it and send it when the connection comes back.

If the connection drops after you cast, you are handed the casts the other side never acknowledged. Sending them again is your decision, because one of them may already have been handled: the acknowledgement can be the thing that got lost.

So if a message must arrive, plan for it. Send it again when the connection is back and make the handler safe to run twice, or have each side ask the other for its current state when they reconnect.

### Arguments go in order, like any function call

A message is a tuple: `{:transfer, from, to, cents}`. Write `{:transfer, to, from, cents}` by mistake and it is still a valid message, because both are strings. This is the same mistake as calling `transfer(to, from, cents)`, and the contract can't catch it for the same reason the compiler can't. The two sides can never disagree about the order, since they share the contract.

### An older peer doesn't have your newer message

Add a message to the contract and deploy one side first. The two still connect and everything they both have still works. Sending the new message returns `{:error, :not_shared}`, and nothing goes over the wire. You find that out when you send it, not when you connect, so keep the contract in one package both applications depend on. [docs/evolving.md](docs/evolving.md) has a test that fails the build when a message you rely on stops being shared.

### One connection has a speed limit

Each connection is run by one Erlang process, which reads, checks and writes every message on it. Your handlers run in their own processes, so a slow handler holds up nothing else. But one connection can only move as many messages as that one process can check. If you hit that, open a second connection.

## How we know it works

| Check | What it covers | Tied to the code by |
|---|---|---|
| Tests and property tests | Every guarantee in [docs/spec.md](docs/spec.md), against real sockets and a proxy that drops, delays and cuts | They run the code |
| Lean proofs | The encoding, the checks on what arrives (types, replies, hellos), and the rules a connection runs by: casts, waiting calls, handlers running, the send queue, the listener's registry, the backoff. Each for every input its law names. Not yet: the frame reader's atom fields, or what two contracts share | Lean reads the Elixir functions themselves |
| TLA+ models | Calls and casts under loss, reconnects and crashes: every ordering of a small model | The model's traces are replayed, step by step, through the real cast and call rules and through the pure core of the peer that decides what a connection does |
| Broken copies | Deliberately wrong versions of those rules | The replay has to catch each one |
| Tamarin model | The handshake, against an attacker who controls the network: with a secret, while a secret is being changed, and with certificates alone | Fixed test vectors, and a test that fails when the model and the code disagree on what a proof covers |
| Dialyzer | The types | It reads the code |

CI runs all of them. A proof about a model that has drifted from the code proves nothing, so each model is either checked against the code or says here that it is not. [docs/testing.md](docs/testing.md) says what each covers and what none of them does, and [docs/security.md](docs/security.md) says what Hermetic protects against.

No outside security reviewer has read the handshake or the certificate code yet.

## What else could do this

Each of these was tried or read closely first.

### Distributed Erlang (with libcluster or Horde)

Connects BEAM nodes so any process on one can message any process on another.

**Why not:** a connected node can run any function on the other, and nothing limits that. It also expects a steady network between machines in one place.

### Partisan

A replacement for the networking under distributed Erlang. It lets a cluster grow to many more nodes and stops one large message from holding up the rest.

**Why not:** it changes how big a cluster can get, not who is in it. Every member is still fully trusted.

### gen_rpc

Remote calls over their own TCP connections, not over the cluster's.

**Why not:** the caller still names any module and function to run on the other side.

### UBF

Joe Armstrong's design from 2002. Two sides agree on a contract of message types, and a checker on the connection rejects everything else. This is the idea Hermetic is built on.

**Why not:** it isn't maintained, it has its own data format, and its contract tracks a conversation's state, which doesn't survive a connection that drops and comes back.

### HTTP and JSON

What Loopyard used first, and what most people would reach for. It works and it is as proven as anything gets.

**Why not:** it is a lot of plumbing between two applications that are both Elixir. Every message becomes a route, a JSON encoding and a decoder that turns strings back into the atoms and tuples you started with. It also only goes one way, so for the server to tell an agent something, the agent needs its own endpoint, an address the server can reach and a second credential check. Retries and heartbeats are yours to write.

### gRPC

Contracts with good rules for changing them. Hermetic borrowed one: a field never changes its meaning.

**Why not:** a code generator, an HTTP/2 stack and a second type system, between two applications that already share a language.

### MQTT and NATS

Message brokers built for devices on bad connections.

**Why not:** a broker is a third thing to run, and the broker accepting a message is not your application handling it. You still need acknowledgements between the two ends.

### ZeroMQ and NNG

Messaging sockets with no broker. They sit one level above TCP and do the framing, the reconnecting and patterns like request and reply, so you send messages and not bytes. This is the nearest family to Hermetic.

**Why not:** they hide the connection on purpose. A peer going away is not reported, and messages queued for it wait or are dropped without the sender being told, which is the one thing Hermetic exists to report. A message is bytes with no contract. From Elixir it is also a C library behind a NIF, or a partial rewrite.

### Phoenix Channels

Messages both ways over a WebSocket, with heartbeats and reconnects. You could build this on them.

**Why not:** it is more than the job needs: a web server, a WebSocket and a serializer between two BEAMs. A payload can be anything, and nothing checks it against a contract, so that part would still be yours to write.

## This has been tried before

Most of these ideas are older than Erlang. They didn't fail because they were wrong.

### MIT, 1972

Michael Schroeder's thesis, "Cooperation of Mutually Suspicious Subsystems in a Computer Utility", named the problem: two programs that must work together and neither may assume the other behaves. It was about protection rings on one Multics machine; the phrase outlived them.

### Mainframes, early 1980s

IBM's LU 6.2 (APPC) let programs on different machines hold conversations, and gave them a `CONFIRM` verb: ask the other program to acknowledge, and wait for `CONFIRMED`. That's an application-level acknowledgement, the thing TCP can't give you, forty years ago. It lived and died with SNA networks.

### Xerox, 1984

Birrell and Nelson's "Implementing Remote Procedure Calls" made a remote call look like a local one, building on Xerox's Courier. It shaped everything after it, including the mistake of pretending the network isn't there.

### The transputer, 1980s

In occam, every channel declared a protocol: the exact structure of every message it could carry, checked by the compiler. A contract on the wire, enforced before the program ran. It went down with the transputer.

### MIT, 1984 and 1988

Saltzer, Reed and Clark's "End-to-End Arguments in System Design" showed that only the two ends can know a thing was done: no acknowledgement lower down can say so. Liskov and Shrira's "Promises" then gave Argus call-streams: calls and one-way sends over a stream, delivered in order exactly once, or the stream *breaks* and every call without a reply is told. That is Hermetic's link, nearly word for word, and where its acknowledged casts come from.

### Sun, 1994

Waldo, Wyant, Wollrath and Kendall's "A Note on Distributed Computing" argued that systems hiding the difference between local and remote calls fail at robustness, because partial failure and latency don't go away when you hide them. CORBA and its cousins proved them right.

### SafeErlang, 1997 to 1999

Brown and Sahlin extended Erlang so remotely sourced code could run under a policy restricting what it may call. It needed changes to the runtime, was prototyped as a layer over OTP, and was never adopted.

### UBF, 2002

Joe Armstrong's contract checker, placed between client and server, checking every interaction is legal. Erlang's own co-creator, solving this exact problem. A UBF contract is also a state machine: which messages are legal depends on what was said before. Hermetic's is not, on purpose: a state would have to survive a reconnect, and a connection that drops is the ordinary case here. It stayed a niche format while the world went to HTTP and JSON.

### Why they didn't last

They were tied to platforms that died (SNA, the transputer). They hid the network instead of admitting it (RPC, CORBA). They needed changes to the runtime (SafeErlang). Or they bet on their own format against the web's (UBF).

### Why now

- Both ends speak Elixir, so the contract needs no translation between languages, which is where most of IDL's pain lived.
- The BEAM already has the right semantics. Processes, monitors and timeouts assume failure, so Hermetic doesn't hide the network: every call says ok, error, timeout, interrupted or disconnected. That's Waldo's lesson, taken.
- It's a library, not a runtime change.
- TLS is free, and dialing out over it goes through almost any network.
- Running pieces of one application on machines you don't control (edge nodes, agents, relays) is now ordinary.
- Elixir is gaining a type system, and a contract is exactly what one could check.

## Status

Early. This version, at handshake revision 4, runs in production between Loopyard's server and the agents that dial it. It is not on Hex yet. No one outside the project has reviewed its security, and `Hermetic.Authority`, the certificate authority of its own, is experimental. What changed, release by release, is in the [changelog](CHANGELOG.md).

Working on it? Start with [AGENTS.md](https://github.com/loopyard/hermetic/blob/main/AGENTS.md): the layers, the design rules, and how the proofs stay tied to the code.

Next: casts resent across connections for messages that must not be lost, a WebSocket transport, and a lock file that fails the build when a published contract stops sharing a message.
