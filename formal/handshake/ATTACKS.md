# Attack traces, in plain words

Full traces are in `out/<variant>-<lemma>.spthy` after `./run.sh`.

**tcp hello_secrecy, instance_secrecy (expected).** A client says hello. The real server welcomes it, and the client checks the MAC and sends its proof with `{hello, shape, instance}`. Anyone on the path reads it, because plain TCP is clear text.

**tcp app_data_origin and relay_then_speak_tcp (expected, documented).** The client dials the attacker. The attacker passes the hello, welcome, proof and ready between the client and the real server, unchanged, so both sides finish with the same transcript. The attacker then sends the server a call of its own on that connection, and the server takes it as the proven client's.

**tcp-oldrefusal refusal_authentic (found, now fixed; kept as a control).** This is the code before the fix. The client dials the attacker, or the attacker is on the path. The attacker relays the hello and the real welcome, and the client checks it and sends its proof. Instead of the server's `:ready`, the attacker answers `{:refused, :replaced}`. Nothing in that frame was under a MAC, but the client took it as final: it stopped for good and never dialed again. Now the server sends `{:refused, :replaced, HMAC(secret, "hermetic refused" || T || "replaced")}`, and the client stops only if that MAC checks (`client/5`, `replaced_with_proof/3`). `refusal_authentic` is proved in tcp, tls and tls-noverify, and the control still finds the old attack.

**tcp-oldlive live_replaced_authentic (found, now fixed; kept as a control).** This is the code before the second fix. The handshake completes, either directly or relayed by an attacker the client dialed. The attacker then wrote the bare frame `:replaced` on the connection, and the client stopped for good. Now the server sends `{:replaced, HMAC(secret, "hermetic replaced" || T || "")}` with T from that connection's handshake. A bare or bad frame closes the connection, and the client dials again (`replaced_frame/2`, `replaced?/3`). `live_replaced_authentic` and `stop_no_replay` are proved in tcp, tls and tls-noverify.

**tcp-conflate ready_injective_agreement, refusal_authentic, live_replaced_authentic (control).** If every MAC had the same label, the attacker would relay a real handshake, then replay the server's welcome MAC as the ready, refused or replaced proof. That works whenever the server's hello bytes equal the ready shape, `"replaced"` or `""`. Distinct labels rule this out; so does the encoding, since a hello is an encoded term and never equals those bytes. The welcome and proof agreements hold even under one label.

**tcp and tls server_auth_with_compromised_client (expected).** The secret leaks from any holder. The attacker answers a client's dial (over TLS, a client that dialed the attacker) and makes a valid welcome for the client's nonce. The client accepts it and sends its hello and instance to the attacker. So a compromised client can collect other clients' hellos, including anything `authenticate:` relies on, and answer their calls. docs/security.md ("Tell clients apart") now says so.

**tcp intended_server (a client without the check).** The client means to dial server S1, and the network sends the connection to S2, another honest server with the same contract name and secret. S2 welcomes it, the MAC checks, and the client is connected to S2. The transcript doesn't name the server. A client with `connect(authenticate:)` that accepts only the hello naming S1 is safe: `intended_server` is proved in tcp-check and tls-noverify-check. The check runs after the welcome's proof and before the client sends anything of its own, and S2's hello names S2 under its MAC.

**tcp-check and tls-noverify-check server_auth_with_compromised_client (expected).** The check doesn't help against a holder of the secret, who writes any hello it likes, including one naming S1, under a valid MAC.

**tls-noverify intended_server.** The same thing over TLS, when the client's certificate check doesn't pin S1. Hermetic sets `server_name_indication` from the host but leaves `verify:` to the caller's ssl options (`tls_name/3` in transport.ex), or the instances share one certificate.

**tcp-windowout window_agreement_client, window_agreement_server (control).** If a window travelled beside the MAC'd bytes, the attacker would relay a real handshake and change the window in the proof or ready. The two sides would then end with different windows. With the windows inside the MAC'd bytes, as the code has them, both lemmas are proved.

**tls-nobind relay_server_side, relay_client_side, app_data_origin (control).** With the binding taken out of T, the attacker relays between its TLS session with the client and its own session with the server, and both handshakes complete. This shows that the binding in T is what stops the relay over TLS.
