# Hermetic

**Erlang's messaging, for applications that don't trust each other.**

## Install

It is not on Hex yet. Until it is, take it from GitHub, in both applications:

```elixir
def deps do
  [{:hermetic, github: "loopyard/hermetic", ref: "<commit>"}]
end
```

Pin the same commit at both ends until revision 5 is everywhere: a peer on handshake revision 4 and one on 5 refuse each other. From revision 5 on, each end says which revisions it speaks and the two use the newest they share, so a later one can go out one end at a time. It needs OTP 27 or later.

Two Elixir applications need to talk, and one of them runs somewhere you don't control: a customer's machine, an edge box, a partner's server. Distributed Erlang is out, because connecting two nodes gives each full control of the other. What's left is usually HTTP and JSON, with the retries, the heartbeats and the validation written by hand.

Hermetic is a library for that gap. The two applications share one TCP or TLS socket and the name of a protocol. Only plain data crosses it, and each side answers only the messages it wrote a function clause for. Anything else is refused before your code runs. On your side of the socket it feels like OTP: a call with a timeout, a cast, a watch on the connection. When the network fails, it tells you what it knows: this call never left, this one may have run, these casts were never acknowledged.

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

So the server and an agent need three things from the link: only the messages each side chose to answer get through, both ends always know whether the other is there, and when a message might not have arrived, the sender is told.

## What it looks like

Say you run a chain of coffee shops. Headquarters keeps the gift card balances and sets the prices. Every shop runs your Elixir application on a computer in the back, on the shop's Wi-Fi, which drops out and which you don't control. A shop needs to ask headquarters to charge a gift card. Headquarters needs to tell every shop when a price changes.

### 1. Both sides agree on a name and a version

The protocol is called `"coffee"`, and this is version 1 of it. A message is a tuple of plain data: a shop asks `{:charge, card, cents}`, headquarters answers `{:approved, balance}` or `{:declined, reason}`, and headquarters tells shops `{:price, item, cents}`. Nothing is generated from that. Each side writes clauses for the messages it answers.

### 2. Headquarters listens, under its supervisor

Its handler is a module with a clause for each message a shop may send, matched as a `GenServer`'s are. A shop can ask for `:charge` and nothing else, because no other clause exists. The guards are the checks: a card longer than 19 bytes or a charge over $500 matches no clause, and is answered `{:error, :not_understood}` without any of headquarters' code running.

```elixir
defmodule Coffee.Headquarters do
  @behaviour Hermetic.Handler

  @impl true
  def handle_call({:charge, card, cents}, peer)
      when is_binary(card) and byte_size(card) <= 19 and cents in 1..50_000 do
    Coffee.GiftCards.charge(card, cents, peer)
  end
end

# In headquarters' application:
children = [
  {Hermetic.Listener,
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

The secret is given as `{module, function, arguments}`, so the child spec holds that and not the secret; the listener calls it when it starts. `authenticate:` runs once a shop has proved the secret, and names the connection: `peer.id` in the handler is what it returned.

### 3. Headquarters tells every shop

When a price changes, one line reaches every shop that is connected.

```elixir
Hermetic.broadcast(Coffee.Shops, {:price, "latte", 525})
```

### 4. Each shop dials in, under its supervisor, and calls

A shop has a handler too, for the one message headquarters may send it. Its client is a child in the shop's supervision tree: it dials headquarters, stays connected, and is a process the shop calls like any other, by name.

```elixir
defmodule Coffee.Shop do
  @behaviour Hermetic.Handler

  @impl true
  def handle_cast({:price, item, cents}, peer) when is_binary(item) and cents in 0..10_000 do
    send(peer.assigns.till, {:price, item, cents})
  end
end

# In each shop's application:
children = [
  {Hermetic.Client,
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

The connection is encrypted without being asked, and there are no certificates to issue: the secret both sides hold proves each end to the other. `Coffee.GiftCards` is a plain Elixir module that never sees a socket. `elixir examples/coffee.exs` runs both sides, each under its own supervisor, in one script:

```
shop: connected to headquarters
  headquarters: Main Street charges $4.50 to 6012 0000 0000 0042
shop: a latte, $4.50: {:ok, {:approved, 1550}}
  headquarters: Main Street charges $18.00 to 6012 0000 0000 0042
shop: a bag of beans, $18: {:ok, {:declined, :not_enough}}
  headquarters: Main Street charges $4.50 to 1234
shop: a card nobody issued: {:ok, {:declined, :no_such_card}}
shop: a refund, which nobody wrote: {:error, :not_understood}
headquarters: lattes are $5.25 from now on
shop: told latte is now $5.25, at once
headquarters: restarting
shop: headquarters is gone
shop: a charge meanwhile: {:error, :interrupted} (take cash)
shop: headquarters is back, by itself
  headquarters: Main Street charges $5.25 to 6012 0000 0000 0042
shop: a latte, $5.25: {:ok, {:approved, 1025}}
```

Two log lines are left out: headquarters warns once that it refused a call, and the shop notes that its connection ended.

## This is not distributed Erlang

There is no such thing as an untrusted node. Connect two nodes, by hand or with libcluster, and each can `:erpc.call/4` any function on the other, spawn on it, load code into it and read every process it has. Horde, `:pg` and `:global` all sit on that same connection, and no setting takes any of it away.

So Hermetic doesn't connect them. There is no `Node.connect/1`, no cookie, no EPMD and no distribution port. `Node.list/0` is `[]` on both sides before and after, and neither BEAM has to be a named node ([a test](test/not_distribution_test.exs) holds it to that). The link is an ordinary socket with its own framing and handshake, nearer in kind to a Phoenix Channel or a gRPC stream than to the distribution protocol.

| | Distributed Erlang | Hermetic |
|---|---|---|
| What the other side can do | Anything: call any function, spawn, load code | Send plain data, which reaches only the clauses you wrote for it |
| What crosses | Any term, including pids, references and funs | Plain data, decoded with `[:safe]` and bounded in size and depth before your code runs |
| Who picks the function that runs | The caller, by module and function name | You: one handler module per side, said at start. The wire carries a message, never a module |
| What you hold | A pid on another node | A local process that stands for the connection |
| Trust | One cookie, total | Only your handler's clauses, after proof of a shared secret or a certificate |
| When the link drops | `:nodedown`; messages in flight are gone | Each call says whether it left; unacknowledged casts are handed back |

You give up what makes a cluster a cluster. No pid of theirs reaches you, so you can watch the connection but not one of their processes. There are no process groups, no global registry and no location transparency. Those are the powers a peer you don't trust must not have.

The two work together. Use distribution inside a cluster of machines you own, and Hermetic at its edge, on the socket to a machine you don't.

## How it is built

Three parts, stacked. Each one only knows the one below it.

```
 your code      GiftCards.charge(card, cents, peer)
 ────────────────────────────────────────────
 handler        the clauses that answer a message
 codec          plain data only, bounded
 ────────────────────────────────────────────
 connection     call, cast, watch
                handshake, heartbeats,
                reconnects, acknowledgements
 ────────────────────────────────────────────
 link           TLS, TCP, Unix socket, memory
```

The connection alone would carry any Erlang term, which is what makes distributed Erlang unsafe with a stranger. The codec lets through only plain data, and the handler is the list of what you agreed to answer, which is why the other machine can't call whatever it likes. The codec doesn't know about connections and the link doesn't know about messages ([a test](test/layers_test.exs) holds the code to that), so either could be used without the other.

## What you get

### A handler is the list of what you answer

One module per side, with `handle_call/2` and `handle_cast/2`. A message no clause matches is not a crash: a call is answered `{:error, :not_understood}`, a cast is dropped, and either is a telemetry event. No code crosses the wire, and the other side never names a module or a function.

### Only plain data reaches your code

Each frame is decoded with `[:safe]`, so a peer can't create atoms, and then has to be plain data: binaries, numbers, atoms, and proper lists, tuples and maps of them, at most 16 deep and no bigger than `max_frame_bytes:`. A pid, a reference, a port, a function or a struct is refused before your code runs. A refused call is answered `{:error, :refused}`, a refused cast is dropped and logged, and the connection stays up. A frame that isn't a term at all closes it.

Hermetic checks nothing more about a message than that. Whether a field is a string, how long it is and whether a number is in range is for the guards in your clauses:

```elixir
# Headquarters' clause says: when is_binary(card) and byte_size(card) <= 19 and cents in 1..50_000
Hermetic.call(Coffee.HQ, {:charge, card, 450})        # {:ok, {:approved, 1550}}
Hermetic.call(Coffee.HQ, {:charge, card, 9_999_999})  # {:error, :not_understood}: no clause matched
Hermetic.call(Coffee.HQ, {:charge, card, self()})     # {:error, {:invalid, :not_plain}}, never sent
# A peer that sends a pid anyway, with its own client, is answered {:error, :refused}.
```

### A call tells you whether it left

| What happened | What `call/3` returns | Safe to ask again? |
|---|---|---|
| Answered | `{:ok, reply}` | |
| Never sent | `{:error, :disconnected}` | Yes |
| Sent, then the link dropped | `{:error, :interrupted}` | It may have run |
| Sent, no answer in time | `{:error, :timeout}` | It may have run |
| The other side has no clause for it | `{:error, :not_understood}` | No: it did not run, and won't |
| The other side turned it down | `{:error, :refused}` | No |
| The other side was running all the calls it takes | `{:error, {:remote, :busy}}` | Yes, if you take its word |
| It ran, and its reply names an atom this side's code doesn't have | `{:error, :reply_not_understood}` | No: it ran |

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

### A protocol has versions, and the two sides agree on one

Each side says the versions it speaks, `versions: [1, 2]`. When they connect, the listener picks the highest both list, and each handler is told it as `peer.version`. A listener that speaks 1 and 2 serves old and new clients at once; with no version in common, or another protocol's name, the client is refused at the hello. The handshake's proofs cover the name, both lists and the pick, so nobody on the path can talk two sides down to an older version. [docs/evolving.md](docs/evolving.md) says how to change a protocol safely.

## Pick the link by distance

The handler, the checks and `call`, `cast` and `watch` are the same whatever carries them.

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
   │◄════════ messages ═══════════►│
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
{Hermetic.Client, identity: shop, server: "hq", ...}
```

Each end shows its certificate, and the other accepts it only if the same root signed it. `authenticate:` is given the name in the certificate, which the machine can't change. A certificate issued to a client is refused as a server's, so one shop can't pose as headquarters to another. Each shop also names the server it means, `server: "hq"`, and refuses a server certificate issued to any other name, so a second server's leaked key can't answer for headquarters.

The server's certificate lasts 30 days, so a leaked one stops working on its own; a listener that reads its `identity:` from a function shows a renewed one from the next connection, with nothing stopping. The shops' certificates don't expire unless you ask, so no shop stops working on a date nobody remembered: headquarters refuses a shop by name whenever it likes. [docs/operations.md](docs/operations.md) covers the rest: storing them, renewing the server's, taking one back, renewing a shop's over its own connection, and changing the root or a secret with nothing stopping.

Plain TCP is still there for a network that already encrypts, and for watching the traffic on your own machine.

## Sharp edges

### Messages, not files

Every message is held whole in memory on both sides, and is at most `max_frame_bytes` (1 MB by default; raise it if you need to). A bigger one is refused before it is sent. For files and anything without a size you know, send a URL or open a socket of its own. [docs/limits.md](docs/limits.md) lists every bound, what happens at it, and the sizes that work in practice.

### Plain TCP is not encrypted

The secret proves who answered when the connection opened. Someone on the path can still read everything after, and take over the connection. Only claim `:network_encrypts` when it is true.

### One secret is one identity

With a shared secret, every machine that holds it is equally trusted and names itself. Any of them can claim another's name and, since the newest connection wins, push it off. If that matters, give each machine its own certificate.

### A cast is never sent again for you

Cast while the connection is down and you get `{:error, :disconnected}`. The message is dropped. Hermetic does not hold it and send it when the connection comes back.

If the connection drops after you cast, you are handed the casts the other side never acknowledged. Sending them again is your decision, because one of them may already have been handled: the acknowledgement can be the thing that got lost.

So if a message must arrive, plan for it. Send it again when the connection is back and make the handler safe to run twice, or have each side ask the other for its current state when they reconnect.

### Arguments go in order, like any function call

A message is a tuple: `{:transfer, from, to, cents}`. Write `{:transfer, to, from, cents}` by mistake and it is still a valid message, because both are strings. This is the same mistake as calling `transfer(to, from, cents)`, and no guard can catch it, for the same reason the compiler can't.

### Nothing checks a message's fields but your guards

Hermetic used to take a contract that listed every field's type and size and checked each message against it. It doesn't any more. A message that reaches a clause is plain data and nothing else: a clause written `def handle_call({:charge, card, cents}, _peer)` with no guards will be handed a binary as big as `max_frame_bytes:` allows for `card` if a peer sends one. The same goes for the hello given to `authenticate:` and for the reply a call gets back. Write the guards, and treat a reply as you would any input.

### An older peer doesn't have your newer message

Add a clause on one side and deploy it first. The two still connect and everything they both have still works. A call the other side has no clause for returns `{:error, :not_understood}`; a cast it has no clause for is dropped there, and the sender isn't told. You find out when you send it, not when you connect. When that isn't good enough, raise the version and branch on `peer.version`. [docs/evolving.md](docs/evolving.md) shows both.

The same goes for a new atom. The older side's code has never loaded `:refund`, so it can't even decode `{:refund, order}`. Each message travels as bytes of its own, so only that one fails: the call is `{:error, :not_understood}`, the cast is dropped, and every other call on the connection carries on. A reply naming an atom the caller has never loaded is `{:error, :reply_not_understood}`: it ran, and only its answer is lost. A hello is different, because nothing is up yet: a server that can't decode a client's hello refuses it, and the client logs a warning that says which end to upgrade. Put new values in a hello as strings.

### A call can overtake a cast sent before it

Casts are handled one at a time, in the order they were sent. Calls are not in that queue: each runs as soon as it arrives, in a process of its own. So this can read the old value:

```elixir
:ok = Hermetic.cast(hq, {:set_price, :latte, 450})
{:ok, price} = Hermetic.call(hq, {:price, :latte})  # can still be the price from before
```

Everything one process sends leaves in order. A call can still run before a cast it followed has been handled. When a call must see the casts before it, wait for them first: `:ok = Hermetic.sync(hq)` returns once the other side has handled every cast sent so far.

### One connection has a speed limit

Each connection is run by one Erlang process, which reads, checks and writes every message on it. Your handlers run in their own processes, so a slow handler holds up nothing else. But one connection can only move as many messages as that one process can check. If you hit that, open a second connection.

## How we know it works

| Check | What it covers | Tied to the code by |
|---|---|---|
| Tests and property tests | Every guarantee in [docs/spec.md](docs/spec.md), against real sockets and a proxy that drops, delays and cuts | They run the code |
| Lean proofs | That the check for plain data answers for every term and never raises, and the rules a connection runs by: casts, waiting calls, handlers running, the send queue, the listener's registry, the backoff. Each for every input its law names. Not yet: the frame reader's atom fields, or that a handler's missing clause is told from a deeper error | Lean reads the Elixir functions themselves |
| TLA+ models | Calls and casts under loss, reconnects and crashes: every ordering of a small model | The model's traces are replayed, step by step, through the real cast and call rules and through the pure core of the peer that decides what a connection does |
| Broken copies | Deliberately wrong versions of those rules | The replay has to catch each one |
| Tamarin model | The handshake, against an attacker who controls the network: with a secret, while a secret is being changed, and with certificates alone; and that nobody on the path can make two sides settle on an older version | Fixed test vectors, and a test that fails when the model and the code disagree on what a proof covers |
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

Joe Armstrong's design from 2002. Two sides agree on a contract of message types, and a checker on the connection rejects everything else. Hermetic started from this idea.

**Why not:** it isn't maintained, it has its own data format, and its contract tracks a conversation's state, which doesn't survive a connection that drops and comes back.

### HTTP and JSON

What Loopyard used first, and what most people would reach for. It works and it is as proven as anything gets.

**Why not:** it is a lot of plumbing between two applications that are both Elixir. Every message becomes a route, a JSON encoding and a decoder that turns strings back into the atoms and tuples you started with. It also only goes one way, so for the server to tell an agent something, the agent needs its own endpoint, an address the server can reach and a second credential check. Retries and heartbeats are yours to write.

### gRPC

Typed service definitions with good rules for changing them. Hermetic borrowed one: a message never changes its meaning within a version.

**Why not:** a code generator, an HTTP/2 stack and a second type system, between two applications that already share a language.

### MQTT and NATS

Message brokers built for devices on bad connections.

**Why not:** a broker is a third thing to run, and the broker accepting a message is not your application handling it. You still need acknowledgements between the two ends.

### ZeroMQ and NNG

Messaging sockets with no broker. They sit one level above TCP and do the framing, the reconnecting and patterns like request and reply, so you send messages and not bytes. This is the nearest family to Hermetic.

**Why not:** they hide the connection on purpose. A peer going away is not reported, and messages queued for it wait or are dropped without the sender being told, which is the one thing Hermetic exists to report. A message is bytes, with nothing checked. From Elixir it is also a C library behind a NIF, or a partial rewrite.

### Phoenix Channels

Messages both ways over a WebSocket, with heartbeats and reconnects. You could build this on them.

**Why not:** it is more than the job needs: a web server, a WebSocket and a serializer between two BEAMs. A payload is JSON by default, so atoms and tuples become strings and lists and back, and the reports of what left and what was acknowledged would still be yours to write.

## This has been tried before

Most of these ideas are older than Erlang. They didn't fail because they were wrong.

### MIT, 1972

Michael Schroeder's thesis, "Cooperation of Mutually Suspicious Subsystems in a Computer Utility", named the problem: two programs that must work together and neither may assume the other behaves. It was about protection rings on one Multics machine; the phrase outlived them.

### Mainframes, early 1980s

IBM's LU 6.2 (APPC) let programs on different machines hold conversations, and gave them a `CONFIRM` verb: ask the other program to acknowledge, and wait for `CONFIRMED`. That's an application-level acknowledgement, the thing TCP can't give you, forty years ago. It lived and died with SNA networks.

### Xerox, 1984

Birrell and Nelson's "Implementing Remote Procedure Calls" made a remote call look like a local one, building on Xerox's Courier. It shaped everything after it, including the mistake of pretending the network isn't there.

### The transputer, 1980s

In occam, every channel declared a protocol: the exact structure of every message it could carry, checked by the compiler, before the program ran. It went down with the transputer.

### MIT, 1984 and 1988

Saltzer, Reed and Clark's "End-to-End Arguments in System Design" showed that only the two ends can know a thing was done: no acknowledgement lower down can say so. Liskov and Shrira's "Promises" then gave Argus call-streams: calls and one-way sends over a stream, delivered in order exactly once, or the stream *breaks* and every call without a reply is told. That is Hermetic's link, nearly word for word, and where its acknowledged casts come from.

### Sun, 1994

Waldo, Wyant, Wollrath and Kendall's "A Note on Distributed Computing" argued that systems hiding the difference between local and remote calls fail at robustness, because partial failure and latency don't go away when you hide them. CORBA and its cousins proved them right.

### SafeErlang, 1997 to 1999

Brown and Sahlin extended Erlang so remotely sourced code could run under a policy restricting what it may call. It needed changes to the runtime, was prototyped as a layer over OTP, and was never adopted.

### UBF, 2002

Joe Armstrong's contract checker, placed between client and server, checking every interaction is legal. Erlang's own co-creator, solving this exact problem. A UBF contract is also a state machine: which messages are legal depends on what was said before. Hermetic has no contract language at all, only function clauses, and keeps no state per connection for them: a state would have to survive a reconnect, and a connection that drops is the ordinary case here. It stayed a niche format while the world went to HTTP and JSON.

### Why they didn't last

They were tied to platforms that died (SNA, the transputer). They hid the network instead of admitting it (RPC, CORBA). They needed changes to the runtime (SafeErlang). Or they bet on their own format against the web's (UBF).

### Why now

- Both ends speak Elixir, so a message needs no translation between languages, which is where most of IDL's pain lived. A function clause with guards already says what a message must look like.
- The BEAM already has the right semantics. Processes, monitors and timeouts assume failure, so Hermetic doesn't hide the network: every call says ok, error, timeout, interrupted or disconnected. That's Waldo's lesson, taken.
- It's a library, not a runtime change.
- TLS is free, and dialing out over it goes through almost any network.
- Running pieces of one application on machines you don't control (edge nodes, agents, relays) is now ordinary.

## Status

Early. The version before this one, at handshake revision 4, runs in production between Loopyard's server and the agents that dial it. This one is revision 5, which replaced contracts with handlers and versions and is the first whose peers agree on the revision itself, and has not run in production yet. It is not on Hex yet. No one outside the project has reviewed its security, and `Hermetic.Authority`, the certificate authority of its own, is experimental. What changed, release by release, is in the [changelog](CHANGELOG.md).

Working on it? Start with [AGENTS.md](https://github.com/loopyard/hermetic/blob/main/AGENTS.md): the layers, the design rules, and how the proofs stay tied to the code.

Next: casts resent across connections for messages that must not be lost, and a WebSocket transport.
