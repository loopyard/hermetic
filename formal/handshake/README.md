# Handshake model (Tamarin)

`handshake.spthy` models the revision 2 handshake in `lib/hermetic/handshake.ex` (`client/5`, `server/5`: hello, welcome, proof, ready with both sides' windows, the `:replaced` refusal after the proof, and `{:replaced, mac}` on a live connection, each under its own MAC) against a Dolev-Yao attacker. `./run.sh` checks every lemma on its own and exits 1 if any verdict differs from the expected one. It writes logs and traces to `out/`, and `summary.txt` is the last run. Attack traces are described in `ATTACKS.md`.

HMAC is a keyed hash: `hmac(k, <label, T, bytes>)`, which nobody can compute without `k`. The real MAC input is unambiguous (the labels hold no zero byte and T is length-prefixed), so tupling is faithful. The canonical encoding of T is a tuple. Shapes are a public function of the fingerprint. Server hellos are public, and client hellos and instances are fresh. Each side's window (`max_casts`) is a public term inside the bytes its proof covers. Every client and server holds one secret, and a `Reveal` rule leaks it, as a compromised client would. Frame sizes, decoding, `Contract.shared/2`, the server's `authenticate:` and timeouts are left out. Each server accepts one call after the handshake, which is enough for the properties.

There are ten variants. In `tcp`, the binding is a constant and every message goes through the attacker. In `tls`, each connection gets a fresh exporter value known only to its two ends. The attacker can dial any server, and a client can dial the attacker, who then knows that connection's value. TLS pins the server only in that the client reaches the server it dialed. `tcp-check` and `tls-noverify-check` model a client whose `connect(authenticate:)` (`intended/3`) accepts only the server it meant, where each server's hello names itself. `tls-noverify` adds a dial that lands on a different honest server, as when certificates aren't checked against the name or instances share one. `tls-nobind` is a control: TLS, but T without the binding. Its relay lemmas must fail, and they do. `tcp-oldrefusal` is a control too: the bare refusal from before the fix. Its `refusal_authentic` must fail, and it does. `tcp-oldlive` is the bare live `:replaced` from before the second fix, and its `live_replaced_authentic` must fail. `tcp-conflate` gives all five MACs one label. `tcp-windowout` sends the windows beside the MAC'd bytes, and its window lemmas must fail.

| Lemma | Claim (brief number, or docs/security.md line) | tcp | tls |
|---|---|---|---|
| exec_same, exec_diff | sanity: honest runs finish (same and different fingerprints) | trace exists | trace exists |
| welcome_injective_agreement | 1, 4, 7: can't get past the handshake without the secret; a recorded proof fails | proved | proved |
| proof_injective_agreement | 2, 4, 7: same, for the client's proof | proved | proved |
| ready_injective_agreement | 6: fingerprints and shapes can't be swapped | proved | proved |
| window_agreement_client, window_agreement_server | both sides agree on both windows (lowered: stall at `:busy`; raised: closed as `:overloaded`) | proved | proved, also in tls-noverify |
| hello_secrecy, instance_secrecy | 3: hello goes only to a proven server | attack (expected: clear text) | proved |
| app_data_origin | 5: over TLS a proof is no use on another connection | attack (expected, documented relay) | proved |
| relay_then_speak_tcp | 5: the documented relay, as a trace | trace exists (expected) | n/a |
| relay_server_side, relay_client_side | 5: a relay with two TLS sessions completes neither | n/a | proved |
| server_auth_with_compromised_client | 8: any holder of the secret | attack (expected) | attack (expected) |
| intended_server | 8: the client reaches the server it meant | attack without the check; proved in tcp-check | proved; tls-noverify: attack without the check, proved in tls-noverify-check |
| server_auth_with_compromised_client, in tcp-check and tls-noverify-check | 8: the check doesn't stop a holder of the secret | attack (expected) | attack (expected) |
| refusal_authentic | security.md:39: a client stops for good at the handshake only under the server's proof | proved (was an attack: found and fixed; the `tcp-oldrefusal` control still finds it) | proved, also in tls-noverify |
| live_replaced_authentic | security.md:39: "a stranger ... passing the real server's welcome along, can't stop it" | proved (was an attack: found and fixed; the `tcp-oldlive` control still finds it) | proved, also in tls-noverify |
| stop_no_replay | a recorded refused or replaced proof stops no other client and no later connection | proved | proved, also in tls-noverify |
| tls-nobind: relay_*, app_data_origin | control | n/a | attack (as required) |
| tcp-oldrefusal: refusal_authentic; tcp-oldlive: live_replaced_authentic | controls | attack (as required) | n/a |
| tcp-conflate: welcome, proof / ready, refusal, live_replaced | control: one label for all MACs | proved / attack (as required) | n/a |
| tcp-windowout: window_agreement_* | control | attack (as required) | n/a |

There is no reflection lemma of its own. A reflected or relabelled MAC would be an accept with no matching send, and the agreement and stop lemmas rule that out. The labels `server`, `client`, `ready`, `refused` and `replaced` differ. `tcp-conflate` shows they matter: with one label, a welcome MAC over a server hello equal to the ready shape, `"replaced"` or `""` passes as that frame's proof. Real hellos are encoded terms (first byte 131), so they never equal those bytes. The labels make that safety hold without relying on the encoding. Replay is excluded because each stop is proved against the same T as the server's stop, and T holds both nonces and, over TLS, the binding. `stop_no_replay` also shows no T stops two clients.

The run used Tamarin 1.12.0 and Maude 3.5.1 on an Apple M1 Max. All 62 lemma runs took 501 s, every verdict was the expected one, and no lemma took more than 65 s.

What is not checked: configurations without `secret:` on either side (`mac/4` and `proven/5` then accept anything), the older proof and ready forms that `opened/1` and `windowed/1` still accept without a window (they are under the MAC, so the attacker can't produce them), `:local` and `:memory` (modelled as TCP, though the OS keeps a local socket private), TLS 1.2, and anything after the handshake beyond one call.
