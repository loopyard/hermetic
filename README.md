# Hermetic

Erlang's messaging, for nodes that don't trust each other.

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

That's the whole thing. Your modules stay plain Elixir; they never see a socket, a frame, or a message the contract doesn't allow. `elixir examples/coffee.exs` runs both sides in one script: charges, a price change pushed to the shop, and headquarters restarting while the shop carries on. [docs/guide.md](docs/guide.md) walks through how Loopyard uses it between two real applications, and [docs/security.md](docs/security.md) says what it protects against and what it doesn't.

## What we wanted

We run a relay on machines we don't fully control, talking to a central application that handles money. Both are Elixir. We wanted them to talk like Erlang processes do (call with a timeout, cast, monitor) over a network that is slow, drops connections, and sometimes carries someone hostile.

And we wanted it impossible for one side to make the other do anything that wasn't agreed in advance.

## What we looked at

**Distributed Erlang.** The obvious answer, and the reason this library exists. Connecting two nodes with a shared cookie gives each full control of the other: spawn anywhere, call any function, send closures to run, create atoms until the VM falls over. It's built for one system spread over machines you own. There is no "this peer is untrusted" setting. It also runs everything over one connection; since OTP 22 a big message goes in fragments, so it holds up the small ones behind it less than it did, but it is still one queue.

**Partisan.** A research replacement for Erlang distribution with pluggable topologies and several connections per peer, which fixes the head-of-line problem. It keeps distribution's model of trust, though: peers are members of one system.

**gen_rpc.** RPC over its own TCP connections, out of band from distribution, so it scales better than `:rpc`. But you call any module and function on the other side. That's exactly the power we needed to take away.

**UBF, by Joe Armstrong.** The closest in spirit, and around twenty years earlier. Two parties agree on a contract of message types and states, and a checker on the connection rejects anything outside it. This is the idea Hermetic is built on. UBF never became something you'd reach for in a modern Elixir project, and isn't maintained.

**HTTP with JSON, or with Erlang terms.** What we started with. It works for one question. Then you want the other side to tell you something, and need an endpoint over there, its address, retries, and a second secret check. Every new message is a new endpoint and another place to get trust wrong. JSON also throws away Elixir's types.

**gRPC and Protocol Buffers.** Good contracts, good versioning rules, and we borrowed the discipline: fields never move or change meaning. But it's a code generator, an HTTP/2 stack and a foreign type system, for two Elixir applications that already share a language.

**MQTT (EMQX, VerneMQ) and NATS.** Real message brokers, made for flaky devices, with delivery levels that map neatly onto what we needed. They put a broker between the two sides, and the broker accepting a message isn't your application handling it, so you still need ids and acknowledgements at the ends. Right for thousands of devices; too much machinery for a link between two applications you write.

**Phoenix Channels.** Excellent over WebSockets, with heartbeats and reconnects. But payloads are free-form and nothing checks a message against a contract. A Channel is a good thing to carry Hermetic, not a replacement for it.

## This has been tried before

Most of these ideas are older than Erlang. They didn't fail because they were wrong.

**MIT, 1972.** Michael Schroeder's thesis, "Cooperation of Mutually Suspicious Subsystems in a Computer Utility", named the problem: two programs that must work together and neither may assume the other behaves. It was about protection rings on one Multics machine; the phrase outlived them.

**Mainframes, early 1980s.** IBM's LU 6.2 (APPC) let programs on different machines hold conversations, and gave them a `CONFIRM` verb: ask the other program to acknowledge, and wait for `CONFIRMED`. That's an application-level acknowledgement, the thing TCP can't give you, forty years ago. It lived and died with SNA networks.

**Xerox, 1984.** Birrell and Nelson's "Implementing Remote Procedure Calls" made a remote call look like a local one, building on Xerox's Courier. It shaped everything after it, including the mistake of pretending the network isn't there.

**The transputer, 1980s.** In occam, every channel declared a protocol: the exact structure of every message it could carry, checked by the compiler. A contract on the wire, enforced before the program ran. It went down with the transputer.

**MIT, 1984 and 1988.** Saltzer, Reed and Clark's "End-to-End Arguments in System Design" showed that only the two ends can know a thing was done: no acknowledgement lower down can say so. Liskov and Shrira's "Promises" then gave Argus call-streams: calls and one-way sends over a stream, delivered in order exactly once, or the stream *breaks* and every call without a reply is told. That is Hermetic's link, nearly word for word, and where its acknowledged casts will come from.

**Sun, 1994.** Waldo, Wyant, Wollrath and Kendall's "A Note on Distributed Computing" argued that systems hiding the difference between local and remote calls fail at robustness, because partial failure and latency don't go away when you hide them. CORBA and its cousins proved them right.

**SafeErlang, 1997 to 1999.** Brown and Sahlin extended Erlang so remotely sourced code could run under a policy restricting what it may call. It needed changes to the runtime, was prototyped as a layer over OTP, and was never adopted.

**UBF, 2002.** Joe Armstrong's contract checker, placed between client and server, checking every interaction is legal. Erlang's own co-creator, solving this exact problem. A UBF contract is also a state machine: which messages are legal depends on what was said before. Hermetic's is not, on purpose: a state would have to survive a reconnect, and a connection that drops is the ordinary case here. It stayed a niche format while the world went to HTTP and JSON.

**Why they died.** They were tied to platforms that died (SNA, the transputer). They hid the network instead of admitting it (RPC, CORBA). They needed changes to the runtime (SafeErlang). Or they bet on their own format against the web's (UBF).

**Why now.**
- Both ends speak Elixir, so the contract needs no translation between languages, which is where most of IDL's pain lived.
- The BEAM already has the right semantics. Processes, monitors and timeouts assume failure, so Hermetic doesn't hide the network: every call says ok, error, timeout, interrupted or disconnected. That's Waldo's lesson, taken.
- It's a library, not a runtime change.
- TLS is free, and dialing out over it goes through almost any network.
- Running pieces of one application on machines you don't control (edge nodes, agents, relays) is now ordinary.
- Elixir is gaining a type system, and a contract is exactly what one could check.

## What we got

**A contract.** Messages, their fields and types in order, which side may send each, and the replies a call may get. Shared by both sides, and nothing but description: no code crosses the wire.

**The seal.** Every frame is decoded with `[:safe]`, so no new atoms, then checked against the contract. A wrong type, an oversized field, an extra field, a process id, a reference or a function: refused before your code runs. A frame that isn't a term closes the connection. A message the contract doesn't describe is refused: a call is answered `{:error, :refused}`, a cast is dropped and logged, and the connection stays. A peer can say things; it can't make you do things.

**A router.** Which function answers which message, checked when it compiles. A message the other side may send with no route, a route for a message this side sends, or a route to a function that doesn't exist is a compile error, not a 3 a.m. page.

**Erlang semantics.** `call/3` gives `{:ok, reply}`, `{:error, reason}`, `{:error, :timeout}`, `{:error, :interrupted}` or `{:error, :disconnected}`, nothing else. The error says what you can know: `:disconnected` never left, so asking again is safe; `:interrupted` and `:timeout` were sent and may have run. `cast/2` keeps its order, with none skipped, and is acknowledged when handled. `monitor/1` tells you when the other side comes and goes.

**A network that's allowed to fail.** Length-prefixed frames with a size cap, so there are never half messages or endless ones. Heartbeats both ways, so silence is noticed. Clients reconnect on their own with backoff and jitter. Calls waiting when a connection drops are told immediately. Handlers run in their own processes, with a limit, so one slow answer doesn't block the next. When two connections claim the same identity, the newest wins, so a hung old one can never speak alongside its replacement.

**Contracts, not versions.** A contract is its name and its shape: every message, field, type and size. Two with the same shape are the same contract, wherever they were built. When peers' shapes differ they speak the messages both describe alike, and sending one the other side doesn't share fails at once, before anything is sent. So a contract grows while old nodes are still out there, with no version numbers to keep. [docs/evolving.md](docs/evolving.md) has how to change one safely.

**Production.** IPv6 and names with only IPv6 addresses (Fly's private network), binding a listener to one address, and `:telemetry` events for connections, calls and refusals.

## Which link for which distance

The contract, the checks and `call`/`cast`/`monitor` are the same whatever carries them. What changes with distance is the transport, and what keeps it private:

- **Two programs on one machine:** `transport: :local, path: "..."`, a Unix socket. Not encrypted; the operating system keeps it private, so the listener refuses a folder anyone but its owner can open, and the socket file is the owner's alone.
- **Two machines, LAN included:** `transport: :ssl`, TLS 1.3 only. Always encrypted.
- **Plain `:tcp`:** loopback only, which is where a TCP listener binds unless `ip:` says otherwise (an address in `socket:` is refused, so the rule always sees it). Off loopback it's refused unless you say `unencrypted: :network_encrypts`, a claim that the network encrypts already (WireGuard; Fly's private network). Nobody ends up sending plaintext across a network by accident.
- **One program:** call the function. If you want the contract's boundary anyway (a part that may move to its own machine, or tests without sockets), `transport: :memory, address: ...` runs the whole stack in one BEAM. That trusts the BEAM: nothing stops either side reaching around the contract.

[docs/stack.md](docs/stack.md) has the layers, and which link to pick by what you trust.

## Encryption, and where it runs today

Hermetic's first use is between Loopyard's relays and its main server, inside Fly.io's private network. Fly encrypts that network with WireGuard between machines, so for now Hermetic runs over plain TCP there (`unencrypted: :network_encrypts`), and the network does the encrypting. Hermetic itself has not been layered with encryption in that setup.

That's fine on a private network you trust to be private. Anywhere else, the wire needs its own encryption and each side needs to know who the other really is. The transport already speaks TLS (`transport: :ssl`, with options passed straight to Erlang's `:ssl`). What's missing is everything around it:

- **A root of trust.** A private certificate authority per deployment, so peers trust each other's certificates and nobody else's, not the public web's.
- **A certificate per node**, issued by that authority, with mutual TLS: the server checks the client as carefully as the client checks the server.
- **Identity from the certificate.** Today both sides can prove a shared secret (`secret:`), without sending it, before anything else is said. That proves the other end holds the secret; it can't tell one client from another, since they all hold the same one. With mutual TLS, who a peer is comes from its own certificate.
- **Rotation and revocation** without taking the fleet down.

Hermetic could ship small tooling for this (make an authority, issue a node certificate, wire both into `connect/1` and `listen/1`), or lean on existing tools such as smallstep's `step-ca`. Not decided yet. Until then: plain TCP only inside a network that's already encrypted, and TLS with certificates you manage everywhere else.

## Sharp edges

Things that are true today and that you should know before relying on it.

**Plain TCP is not encrypted.** The secret proves who answered when the connection opened. Someone who can read or rewrite traffic on the path can still read everything after, and take over a connection. That's why Hermetic refuses plain TCP off loopback unless you claim the network encrypts it (`unencrypted: :network_encrypts`), and why that claim should only ever be true: WireGuard, Fly's private network. Everywhere else, TLS.

**One secret is one identity.** Every client holding the secret is equally trusted, and names itself in its hello. Any of them can claim another's name and, since the newest connection wins, push it off. Per-node certificates will fix this; until then, treat everyone with the secret as the same principal. RFC 9257 says the same of any key shared by a group: each member can pass for any other, the server included.

**A cast is acknowledged, not resent.** `cast/2` says `:ok` when it is written. The other side acknowledges it once handled (`sync/2` waits for that), and if the connection ends first you are given back every cast not acknowledged, in order. The other side may have handled any of them (the acknowledgement can be what was lost), and Hermetic does not say them again for you. A cast to a peer that is down answers `{:error, :disconnected}` and is not kept for later. Anything that must arrive needs a way to catch up: in our use, each relay asks for the state of everything it holds once a minute, so a missed revoke is caught within a minute.

**Fields are positional.** A message is a tuple, and a handler gets the fields as arguments in contract order. Two fields of the same type in the wrong order compile and run. Matching shapes stops the two sides disagreeing; it can't stop you swapping arguments on one side.

**Contracts that differ speak only what they share.** Peers whose shapes differ connect and speak the messages both describe alike; a message only one side has fails with `{:error, :not_shared}`. Hermetic can't tell you a message you rely on stopped being shared until you send it, so test it ([docs/evolving.md](docs/evolving.md) has a lock-file test), and keep the contract in a package both applications depend on. We tried two copies first and it's a trap.

**A peer is one process.** Every call and cast to it, and every frame from it, goes through one GenServer. Handlers run elsewhere, but a busy link is bounded by that process. A listener accepts up to `max_peers` connections, including ones still in the handshake, which takes up to 5 s a step (about 10 s over TCP, 15 s over TLS), so a flood of idle connections can fill it.

**A refused message is logged.** A call or cast the contract doesn't allow is logged as a warning, so a peer that keeps sending them fills your logs as well as being refused. A refused hello goes only to `:telemetry`.

**One secret at a time.** Rotating it means every client and the server change together. In our use, a relay keeps working on what it was told while it can't connect, which covers the gap; that is our design, not Hermetic's.

## Status

Early, and in production between two of Loopyard's applications. Working today: contracts with described hellos, routers with compile-time checks, call, cast, broadcast, monitor, a shared secret both sides prove, TCP and TLS, IPv6, heartbeats, reconnects, contracts matched by shape, with fingerprints that hold across OTP releases, limits on calls, casts numbered, windowed and acknowledged, telemetry. Next: per-node certificates and tooling for them, casts resent across connections for messages that must not be lost, a WebSocket transport, a lock file that fails the build when a published contract stops sharing a message, and the fault proxy from the tests as something you can use in yours.

Not yet published to Hex.
