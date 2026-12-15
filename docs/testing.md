# Testing Hermetic, layer by layer

Each layer is tested on its own, fast, before the layer above relies on
it. When something fails higher up, the fix comes with a test at the
lowest layer that can show it: a race found by an integration test that
turns out to be a wrong type gets a type check or a codec property, not
only a longer integration test.

| layer | what is checked | how | speed |
|---|---|---|---|
| 1. types | every public function's inputs and outputs | `@spec` on each, Elixir's type checker (`mix compile --warnings-as-errors`), Dialyzer (`mix dialyzer`) | at compile; Dialyzer a minute |
| 2. contract | a contract compiles to what it says; bad contracts and routers do not compile | unit tests, `Code.compile_string` | milliseconds |
| 3. the seal (codec) | anything valid passes; anything else is refused; nothing crashes it | property tests generated from the contract, and hostile terms | milliseconds |
| 3a. the seal, proven | laws that hold for every input, not the ones a generator thought of: the seal never raises and keeps each bound, plain data holds nothing else, the handshake's frame reader never raises, the canonical bytes tell types apart (`laws/`) | Lean, through Lynx, which reads the compiled code itself, not a model of it | a minute; needs Lean |
| 4. transport | frames whole or not at all, size caps, close after the last frame, owners; each link (`memory_test.exs`, `local_test.exs`, `listener_test.exs`); a listener keeps accepting whatever strangers do; plain TCP refused off loopback | in-BEAM sockets, Unix sockets in a private folder, sockets on loopback, a test certificate authority | seconds |
| 5. peer | call, cast, monitor, shared shapes, identity, reconnects, heartbeats; across reconnects, stops and crashes, every answer reaches its own call (`lifecycle_test.exs`) | two peers on loopback, or in one BEAM over `:memory` when the socket is beside the point; a raw client saying what a real one never would | under two seconds |
| 5a. attacks | each attack a security review found, tried for real and failing: fake servers, relays, trimmed offers, expensive hellos, short proofs, weak secrets (`security_test.exs`) | real sockets, TLS with a test authority | seconds |
| 5b. the hostile wire | generated frames, hostile envelopes and corrupted bytes at each step of the handshake and after it: the listener lives, no atom is made, nothing is left behind, an honest client is still served (`fuzz_test.exs`) | real sockets to a real listener; `FUZZ_RUNS=1000` for a long soak | under a minute |
| 6. faults | the network cutting, stalling and dropping at chosen moments | a proxy between peers that does so on command | seconds |
| 7. the handshake, proven | against someone who owns the network: no welcome, proof, ready or "replaced" accepted without the secret, none replayed, no fingerprint swapped, no relay over TLS; a peer on an older revision is never taken for a current one; what a leaked old secret allows while a secret is being changed; and what holds with certificates and no secret (`formal/handshake`). Tied to the code: fixed vectors for the transcript and every proof, and a test that reads the model and fails when it and the code disagree on a label, what a proof covers, or the revision (`test/handshake_model_test.exs`) | a Tamarin model, with each attack it once found kept as a control that must still be found | twenty-five minutes |
| 8. the peer and its casts, modelled | every order two peers, their handlers and a connection that drops can run in: each call ends once, with its own answer, "never left" is never wrong, casts keep their order and are handed back, a sender that keeps to the window is never cut off, by count or by bytes, and a cancel only ever stops the call it names (`formal/tla`). The cast rules and the table of waiting calls are tied to the code: traces the models generate are replayed through `Hermetic.Casts` and `Hermetic.Calls`, step by step (`test/conformance_*`), and broken copies of the code are shown to be caught. The connection's life is not yet tied to the code | TLA+ models checked by TLC, with old bugs kept as controls, and every action shown to fire | thirty-five minutes |

Layers 2 to 6 run on every `mix test`. CI runs every layer, each as a
job of its own (`.github/workflows/ci.yml`), and the long fuzz nightly.
On your machine, 3a is `MIX_ENV=laws mix test`, which needs Lean
(`lake` on the path; `mix test` does not); 7 and 8 are
`formal/handshake/run.sh` and `formal/tla/run.sh`.

The proofs are of models, except 3a: Tamarin and TLC check what the
model says, and a model can be wrong about the code. So each model
keeps a bug the code once had, and must find it; and what a model
finds becomes an ordinary test at the layer it belongs to. Three bugs
came this way: two refusals a stranger could forge (7, now
`audit_test "S3…"`), and two things Lean could not prove because they
were false (a size past 32 bits, a bound below zero).

A flaky test is a failure: find which layer it belongs to before
loosening anything. (The first one was a test asking a busy machine to
answer in 300 ms. The fix was the test's timing, at layer 5, and the
silence test kept its tight timing on purpose.)
