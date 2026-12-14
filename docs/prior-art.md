# Prior art

Hermetic is old ideas put together for the BEAM. This page says who had each idea first, and why it didn't last. The README says what else was tried before writing it.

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
