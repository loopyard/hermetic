# Testing Hermetic, layer by layer

Each layer is tested on its own, fast, before the layer above relies on
it. When something fails higher up, the fix comes with a test at the
lowest layer that can show it: a race found by an integration test that
turns out to be a wrong type gets a type check or a codec property, not
only a longer integration test.

| layer | what is checked | how | speed |
|---|---|---|---|
| 1. types | every public function's inputs and outputs | `@spec`, Elixir's type checker, `mix compile --warnings-as-errors` | at compile |
| 2. contract | a contract compiles to what it says; bad contracts and routers do not compile | unit tests, `Code.compile_string` | milliseconds |
| 3. the seal (codec) | anything valid passes; anything else is refused; nothing crashes it | property tests generated from the contract, and hostile terms | milliseconds |
| 4. transport | frames whole or not at all, size caps, close after the last frame, owners; each link (`memory_test.exs`, `local_test.exs`, `listener_test.exs`); a listener keeps accepting whatever strangers do; plain TCP refused off loopback | in-BEAM sockets, Unix sockets in a private folder, sockets on loopback, a test certificate authority | seconds |
| 5. peer | call, cast, monitor, shared shapes, identity, reconnects, heartbeats; across reconnects, stops and crashes, every answer reaches its own call (`lifecycle_test.exs`) | two peers on loopback, or in one BEAM over `:memory` when the socket is beside the point; a raw client saying what a real one never would | under two seconds |
| 5a. attacks | each attack a security review found, tried for real and failing: fake servers, relays, trimmed offers, expensive hellos, short proofs, weak secrets (`security_test.exs`) | real sockets, TLS with a test authority | seconds |
| 5b. the hostile wire | generated frames, hostile envelopes and corrupted bytes at each step of the handshake and after it: the listener lives, no atom is made, nothing is left behind, an honest client is still served (`fuzz_test.exs`) | real sockets to a real listener; `FUZZ_RUNS=1000` for a long soak | under a minute |
| 6. faults | the network cutting, stalling and dropping at chosen moments | a proxy between peers that does so on command | seconds |
| 7. concurrency | every order the processes involved can run in | Concuerror on the small pieces that race | minutes, not on every run |
| 8. the delivery protocol | nothing lost, nothing done twice, across any drops and restarts | a TLA+ model, once acknowledged streams exist | separate, by hand |

Layers 2 to 6 run on every `mix test`. Layer 1 runs with
`mix compile --warnings-as-errors`; 7 and 8 run when what they cover
changes.

A flaky test is a failure: find which layer it belongs to before
loosening anything. (The first one was a test asking a busy machine to
answer in 300 ms. The fix was the test's timing, at layer 5, and the
silence test kept its tight timing on purpose.)
