# Prior art

Hermetic is old ideas put together for the BEAM. This page says what we looked at before writing it, and who had each idea first.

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

**MIT, 1984 and 1988.** Saltzer, Reed and Clark's "End-to-End Arguments in System Design" showed that only the two ends can know a thing was done: no acknowledgement lower down can say so. Liskov and Shrira's "Promises" then gave Argus call-streams: calls and one-way sends over a stream, delivered in order exactly once, or the stream *breaks* and every call without a reply is told. That is Hermetic's link, nearly word for word, and where its acknowledged casts come from.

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
