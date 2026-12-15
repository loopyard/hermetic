# Handshake model (Tamarin)

`handshake.spthy` models the revision 4 handshake in `lib/hermetic/handshake.ex` (`client/5`, `server/5`: hello, welcome, proof, ready with both sides' windows, the `:replaced` refusal after the proof, and `{:replaced, mac}` on a live connection, each under its own MAC; then the client's `:here`, which is what lets the server register the connection) against a Dolev-Yao attacker. `./run.sh` checks every lemma on its own and exits 1 if any verdict differs from the expected one. It writes logs and traces to `out/`, and `summary.txt` is the last run. Attack traces are described in `ATTACKS.md`.

## How it is tied to the code

`test/handshake_model_test.exs` runs with `mix test` and fails when the model and the code drift apart:

- **Golden vectors.** `vectors.json` holds fixed inputs (name, fingerprints, nonces, binding, the bytes each frame carries, a secret) and the exact bytes of T and of all five proofs. The test computes them again from the formula in the spec, checks T against `Hermetic.Canonical`, and checks the live `:replaced` proof against `Handshake.replaced_frame/2` and `replaced?/3`.
- **The code on the wire.** The real `client/5` and `server/5` run against each other over a link with no socket, with and without a TLS binding, with the same and with different contracts, with a secret list, with the `:replaced` refusal, and with no secret. Every proof they send, and the T each side ends with, must match the formula for the nonces they picked. The nonces are random inside the code, so the code is held to the formula and the formula to the vectors.
- **The model's own terms.** The test reads `handshake.spthy` with a small `#ifdef` evaluator, for every mode that isn't a control. It checks the revision in the hello and in T, the arity of T and of every frame, which label each frame's MAC uses, the five labels against those in `handshake.ex`, what the refusal and live `:replaced` MACs cover, and the arity of what the proof and ready cover and of a window. A difference fails with a message that names it.
- **Attacks replayed.** Each attack the model finds, or that a control finds, is played against the code. See `ATTACKS.md` for which test does which.

When the handshake changes, change this model, `docs/spec.md` and `test/support/wire.ex` together, run `./run.sh`, and write the vectors again: `WRITE_HANDSHAKE_VECTORS=1 mix test test/handshake_model_test.exs`.

## What is modelled

HMAC is a keyed hash, `hmac(k, <label, T, bytes>)`, that nobody can compute without `k`. The real MAC input can only be read one way (the labels hold no zero byte and T is length-prefixed), so tupling is faithful. T is `<'4', name, cprint, sprint, cnonce, snonce, binding>`, the canonical tuple. Shapes are a public function of the fingerprint. Server hellos are public, and client hellos and instances are fresh. Each side's window, `{max_casts, max_cast_bytes}`, is a pair of public terms inside the bytes its proof covers. A `Reveal` rule leaks a secret, as a compromised client would. Frame sizes, decoding, `Contract.shared/2`, the server's `authenticate:` and timeouts are left out. Each server accepts one call after the handshake, which is enough for the properties.

**Transports.** In `tcp`, the binding is a constant and every message goes through the attacker. In `tls`, each connection gets a fresh exporter value that only its two ends know. The attacker can dial any server, and a client can dial the attacker, who then knows that connection's value. TLS pins the server only in that the client reaches the server it dialed. `tls-noverify` adds a dial that lands on a different honest server. That happens when certificates aren't checked against the name, or when instances share one certificate (the default deployment: no certificate checks, a shared secret). It runs every lemma that applies to TLS, all but `relay_then_speak_tcp`. `tcp-check` and `tls-noverify-check` model a client whose `connect(authenticate:)` (`intended/3`) accepts only the server it meant, where each server's hello names itself.

**Revision.** T starts with the revision, 4. `tcp-oldpeer` adds a server still on revision 2 that holds the same secret. Its hello says 2 and its T had no revision. The attacker can rewrite a client's hello to say 2, but the old server's welcome is never taken, because the two Ts differ. `tcp-revout` is the control: with T as revision 2 had it, the client takes the old server's welcome.

**Here.** Once a client has `ready` it is up, and the first frame it sends is the bare atom `:here`. A server that has sent `ready` is arriving: it is in no registry, and registers (which is what evicts an older connection of the same id) only when it reads `:here`. The model has the order and not the registry, which is in `formal/tla/Peer.tla`: `ServerRegistered(S, T)` comes only after `ClientHere(C, T)` on the same T, so a handshake whose client gave up before `ready` never registers. `:here` carries no proof. Over TLS only the two ends of the connection can write it; over plain TCP the attacker can, as it can any frame after the handshake, and the lemma fails there as `app_data_origin` does. (So over TCP the model's server takes `:here` straight from the attacker, who hands it every frame it reads anyway: the same runs, and the proofs need not search every client that might have said it.) `tls-nohere` is the control: a server that registers once it has sent `ready`, as revision 3 did, and the lemma must fail. One thing is looser than the code, on purpose: the model's server may say the live `{:replaced, mac}` at any time after `ready`, where the code says it only after `:here`. That is more than the code does, so what is proved of a client's stop holds of the code, and those proofs don't go through `:here` (over TCP, with it in the way, `live_replaced_authentic` took 1900 steps instead of 316 and `stop_no_replay` didn't finish in ten minutes).

**Secret lists.** In `tcp-rotate` and `tls-rotate`, secrets come and go, and each client holds two (`secret: [a, b]`, in either order). A client takes a welcome proven with either and uses that one for the rest of the connection (`held/4`). A server proves, and checks the client's proof, with its first secret only (`server/5` takes `hd(secrets(opts))`). The rest of a server's list is never read. What holds is that the client agrees with a server as long as the secret that verified the welcome has not leaked, and a server takes a proof only from a holder of its first secret. What does not hold: an old secret that no server uses any more, leaked while a client still lists it, lets its holder pass as the server to that client. The holder reads the client's hello and instance, and can stop the client for good with a refusal under that secret. Against servers that have moved on it gets nothing.

**Identity only.** `tls-identity` is `identity:` on both ends and no secret. Then `mac/4` gives `nil`, `proven/5` takes any proof, and the handshake itself authenticates nothing. The model gives the attacker the key (`'nokey'`), which is the same power. What holds comes from mutual TLS. Each end shows a certificate from `Hermetic.Authority`. The client takes the server's only if the root signed it with the server role (EKU serverAuth), and the listener demands one (`fail_if_no_peer_cert`) with the client role. The name dialled is not compared, so S is the name in the server's certificate, the one the client's `authenticate:` is given. A machine's key leaking is `RevealCert`. Unless the certificate named leaked, both sides agree on T, both hellos, shapes and windows. The client's hello goes only to the server its certificate names. A stop, at the handshake or on a live connection, comes from a real server unless some server's key leaked. What arrives after the handshake comes from the client the certificate names. Two controls must fail: `tls-identity-noclientcert` (the listener doesn't demand a certificate: anyone gets past it) and `tls-identity-norole` (a client takes a certificate issued for either role: any client's leaked key passes as a server).

**Other controls.** `tls-nobind` is TLS with T missing the binding, and its relay lemmas must fail. `tls-nohere` registers at `ready` (above). `tcp-oldrefusal` is the bare refusal from before the fix, and its `refusal_authentic` must fail. `tcp-oldlive` is the bare live `:replaced` from before the second fix, and its `live_replaced_authentic` must fail. `tcp-conflate` gives all five MACs one label. `tcp-windowout` sends the windows beside the MAC'd bytes, and its window lemmas must fail. `run.sh` fails if the theory has a lemma that no mode runs, and on any Tamarin wellformedness warning.

## Lemmas

| Lemma | Claim (brief number, or docs/security.md line) | tcp | tls |
|---|---|---|---|
| exec_same, exec_diff | sanity: honest runs finish (same and different fingerprints) | trace exists | trace exists |
| welcome_injective_agreement | 1, 4, 7: can't get past the handshake without the secret; a recorded proof fails | proved | proved |
| proof_injective_agreement | 2, 4, 7: same, for the client's proof | proved | proved |
| ready_injective_agreement | 6: fingerprints and shapes can't be swapped | proved | proved |
| window_agreement_client, window_agreement_server | both sides agree on both windows, count and bytes (lowered: stall at `:busy`; raised: closed as `:overloaded`) | proved | proved, also in tls-noverify |
| hello_secrecy, instance_secrecy | 3: hello goes only to a proven server | attack (expected: clear text) | proved |
| app_data_origin | 5: over TLS a proof is no use on another connection | attack (expected, documented relay) | proved |
| relay_then_speak_tcp | 5: the documented relay, as a trace | trace exists (expected) | n/a |
| relay_server_side, relay_client_side | 5: a relay with two TLS sessions completes neither | n/a | proved |
| server_auth_with_compromised_client | 8: any holder of the secret | attack (expected) | attack (expected), also in tls-noverify |
| intended_server | 8: the client reaches the server it meant | attack without the check; proved in tcp-check | proved; tls-noverify: attack without the check, proved in tls-noverify-check |
| server_auth_with_compromised_client, in tcp-check and tls-noverify-check | 8: the check doesn't stop a holder of the secret | attack (expected) | attack (expected) |
| refusal_authentic | security.md:39: a client stops for good at the handshake only under the server's proof | proved (was an attack: found and fixed; the `tcp-oldrefusal` control still finds it) | proved, also in tls-noverify |
| live_replaced_authentic | security.md:39: "a stranger ... passing the real server's welcome along, can't stop it" | proved (was an attack: found and fixed; the `tcp-oldlive` control still finds it) | proved, also in tls-noverify |
| stop_no_replay | a recorded refused or replaced proof stops no other client and no later connection | proved | proved, also in tls-noverify |
| exec_here | sanity: an honest client says `:here` and its server registers | n/a (not run: the lemma below fails there, with a server that registers as its trace) | trace exists, also in tls-noverify |
| here_before_register | a server registers a connection (and so replaces an older one) only after the client that finished that handshake said `:here` | attack (expected: `:here` has no proof, and plain TCP lets anyone write it) | proved, also in tls-noverify; tls-nohere: attack (as required) |
| revision_agreement | a revision 2 server's welcome is never taken by a revision 4 client (tcp-oldpeer) | proved; tcp-revout: attack (as required) | n/a |
| rotation_exec | a client with two different secrets comes up | trace exists | trace exists |
| rotation_welcome_agreement | the client agrees with a server unless the secret that verified the welcome leaked, whatever else it lists | proved | proved |
| rotation_proof_agreement | a server takes a proof only from a holder of its first secret | proved | proved |
| rotation_old_secret_harmless | "only a leak of a secret some server still uses matters": false, an old one still in a client's list passes as the server to it | attack (expected) | attack (expected) |
| rotation_old_secret_cannot_stop | the same old secret stops that client for good | attack (expected) | attack (expected) |
| identity_exec | identity only: honest runs finish | n/a | trace exists |
| identity_welcome_agreement, identity_ready_agreement, identity_window_agreement | identity only: the client agrees with the server its certificate names on T, hello, shapes and windows | n/a | proved; tls-identity-norole: welcome attack (as required) |
| identity_proof_agreement | identity only: the server agrees with the client its certificate names | n/a | proved; tls-identity-noclientcert: attack (as required) |
| identity_hello_secrecy | identity only: the client's hello goes only to the server its certificate names | n/a | proved; tls-identity-norole: attack (as required) |
| identity_refusal_authentic, identity_live_replaced_authentic | identity only: a stop comes from a server, on that T, unless a server's key leaked | n/a | proved |
| identity_here_before_register | identity only: a server registers only after the client of that handshake said `:here`, unless a client's key leaked | n/a | proved |
| identity_app_data_origin | identity only: what arrives after the handshake comes from the client the certificate names | n/a | proved; tls-identity-noclientcert: attack (as required) |
| tls-nobind: relay_*, app_data_origin | control | n/a | attack (as required) |
| tls-nohere: here_before_register | control: register at `ready` | n/a | attack (as required) |
| tcp-oldrefusal: refusal_authentic; tcp-oldlive: live_replaced_authentic | controls | attack (as required) | n/a |
| tcp-conflate: welcome, proof / ready, refusal, live_replaced | control: one label for all MACs | proved / attack (as required) | n/a |
| tcp-windowout: window_agreement_* | control | attack (as required) | n/a |

There is no reflection lemma of its own. A reflected or relabelled MAC would be an accept with no matching send, and the agreement and stop lemmas rule that out. The labels `server`, `client`, `ready`, `refused` and `replaced` differ. `tcp-conflate` shows they matter: with one label, a welcome MAC over a server hello equal to the ready shape, `"replaced"` or `""` passes as that frame's proof. Real hellos are encoded terms (first byte 131), so they never equal those bytes. The labels make that safety hold without relying on the encoding. Replay is excluded because each stop is proved against the same T as the server's stop, and T holds both nonces and, over TLS, the binding. `stop_no_replay` also shows no T stops two clients.

The last run used Tamarin 1.12.0 and Maude 3.5.1 on an Apple M1 Max. It made 102 lemma runs in 18 modes and took 821 s, while the machine was busy with other work. Every verdict was the expected one, and no lemma took more than 71 s. `run.sh` also fails on a Tamarin wellformedness warning, and with `TAMARIN_EXPECT=1.12.0` on any other Tamarin release (CI sets it).

## What is not checked

- Configurations with no `secret:` and no `identity:` (`anyone: true`): nothing is proven, by design.
- `identity:` together with `secret:`. Both checks then apply, so it is at least as strong as each alone; it is not run as a mode of its own.
- A client that must reach one particular server in identity mode. It checks the certificate's name in its own `authenticate:`. The model names the server by its certificate and doesn't model that check.
- Expiry and refusing one certificate's fingerprint, which `authenticate:` does. Changing roots (`Authority.trust/2`) is not modelled either.
- `:local` and `:memory`, modelled as TCP, though the OS keeps a local socket private.
- TLS 1.2, which Hermetic refuses.
- Anything after the handshake beyond one call, and frame sizes and decoding.
