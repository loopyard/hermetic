# Security

What Hermetic protects against, what it doesn't, and why.

## Who we assume is out there

**Someone on the same network who doesn't hold the secret.** They can open connections, send any bytes, and pretend to be a server a client might dial. Hermetic is built to make them useless, with one exception over plain TCP: see "What it doesn't do".

**A client that holds the secret but is broken or compromised.** It can send anything the contract allows, as often as it likes. Hermetic limits what that costs you; it can't stop it from saying allowed things.

**Someone on the path who can read or change traffic.** Plain TCP doesn't stop them. TLS does. See "What it doesn't do".

## What a stranger can't do

**Make your code run.** Every frame is decoded with `[:safe]` (no atoms that don't already exist) and checked against the contract before any handler sees it: the message must be one the contract describes, from the side that may send it, with every field the right type and within its size. Process ids, references, ports and functions are never a contract type, so they never get through.

**Get past the handshake without the secret.** With `secret:`, the server proves it holds the secret first, then the client. Each proof is an HMAC-SHA256, with a label for each side, over the handshake: the contract's name and both sides' fingerprints, both random nonces, the sender's hello, and over TLS keying material exported from the TLS session. The secret never crosses the wire. A proof recorded from one handshake fails in the next, because the nonces differ. A fingerprint can't be swapped to make the two sides share less than they do, because both are in both proofs; the shapes that say what is shared are each under their sender's proof too (the client's with its proof, the server's with `:ready`), and with a secret, each goes only to a side that has proven itself (without one, to anyone who connects).

**Learn who a client is by pretending to be its server.** A client's first message holds only the handshake's revision, the contract's name, its fingerprint and a nonce. Its hello goes only to a server that has proven it holds the secret.

**Make a peer do work before it has proven anything.** The handshake's frames from a side that hasn't proven itself are read as bytes, not decoded: a frame that isn't exactly the shape expected is refused unread. Each hello travels as the bytes of its term, and its proof is checked over those bytes before they are decoded. Until the handshake is done, frames are capped at `max_hello` (64 KB). A secret is at least 32 bytes, and should be random (`:crypto.strong_rand_bytes(32)`): anyone can connect and get a welcome whose proof they could test guesses against offline, so a guessable secret is a broken one.

**Exhaust memory or CPU before saying who they are.** Compressed terms are refused before decoding, because `binary_to_term` inflates them regardless of `[:safe]`: a 194 KB frame became 200 MB in testing. Lists are walked with a bound, and improper lists are refused rather than raising. An integer is 64 bits unless the contract gives it a range, in `:plain` data too, so a bignum of hundreds of kilobytes is refused, not computed on. A hello is checked against the contract before your `authenticate:` sees it; a contract that describes no hello takes only `%{}`. A peer that crashes never shows the secret: no message between Hermetic's processes carries it (the handshake says which secret a connection was proven with by its place in the list), and it's redacted from the state, the last message and the reason in crash reports and `:sys.get_status`. A listener hands its options to its peers encrypted under a key the BEAM makes once and keeps to itself (`Hermetic.Sealed`), so its supervisor's child specs show only ciphertext.

**Hang a slot forever.** The handshake has a five-second limit at each step, the TLS handshake included, and so does your `authenticate:`: it runs in a process of its own, and past `authenticate_timeout:` (5 s) the client is refused `:not_allowed` and the function killed, with a warning logged.

**Stop the listener accepting.** Accepting a connection never waits on it: over TLS the TLS handshake runs in that connection's own process, so a connection that says nothing, or a port scan that connects and leaves, holds up no one else. The kernel queues up to `backlog` (1,024) connections waiting to be accepted.

**Wedge a peer by not reading.** A write that can't finish within `send_timeout` (`dead_after`, 45 s) closes the connection, so a peer that stops reading is declared gone, and its callers told, instead of holding the process in a write.

## What a client with the secret can't do

**Call anything not in the contract,** or send a reply that isn't one of the call's replies.

**Run unbounded work.** At most `max_calls` (100) of its calls are handled at once; past that it's told `:busy`. When its connection ends, its handlers are stopped, so reconnecting doesn't start another `max_calls`. Casts are handled one at a time, and each side tells the other in the handshake how many it will hold unhandled (`max_casts`, 1,000): an honest sender is told `:busy` at that many, and one that sends past it is closed as `:overloaded`. Casts are numbered, and one out of turn (skipped, said twice) closes the connection as a gap; so does an acknowledgement of a cast never sent. That bounds memory, but not tightly: up to `max_casts` frames of up to `max_frame` each can wait, so with large casts and a slow handler, lower one or both.

**Put words in Hermetic's mouth.** A failed call is one of the reasons Hermetic gives (`:refused`, `:busy`, `:no_route`, `:raised`, `:bad_reply`); anything else the other side sends is `:failed`. It can't make a call look as if it timed out or never left.

**Speak alongside its replacement.** When a second connection claims the same id, the older one is told it was replaced and closed, and its handlers and casts stop at once. A run of a client that was replaced and missed being told (it was frozen, or the frame was lost) is turned away if it dials again, so it can't evict its replacement. Being told it was replaced is the one refusal that stops a client for good, so it is believed only under the server's proof, made over that handshake: said bare, before the welcome, after it, or on a connection already up, the client dials again. A stranger answering a client's dial, or passing the real server's welcome along, can't stop it. (The model of the handshake in `formal/handshake` found two of these: neither the refusal after the welcome nor `:replaced` on a live connection used to carry a proof.)

## What it doesn't do

**Encrypt plain TCP.** Over `transport: :tcp`, everything, the handshake included, is readable and changeable by someone on the path, who could also take over the connection. So Hermetic won't dial or listen with plain TCP off loopback unless told `unencrypted: :network_encrypts`, which should only ever be said of a network that does (WireGuard, Fly's private network). Where a listener binds is said with `ip:`, which this rule checks; an address in `socket:` is refused. Between machines, LAN included, use `transport: :ssl`. It needs a secret, certificates you verify, or both: with a secret alone the listener makes its own certificate, nobody checks it, and what proves each end is the secret's proof over that TLS session (the `tls-noverify` variant in `formal/handshake`). That secret must be random, as `secret:` requires 32 bytes for: the server proves first, so anyone who dials a listener is shown a proof and can test guesses against it at leisure. It speaks TLS 1.3 only: under TLS 1.2, OTP's TLS has no extended master secret, so the session binding below could be shared by two sessions. Between programs on one machine, `transport: :local`: a Unix socket the listener only opens in a folder no one but its owner can reach, so the operating system keeps it private.

**Stop a relay over plain TCP.** A server a client is tricked into dialing can pass the handshake through to the real one, untouched, and then speak on the connection it opened: the proofs say who was there when it opened, nothing after. Over TLS this fails, because each proof covers the TLS session it was made on, and a relay has two. This is the same "someone on the path" as above, and the same answer: a network that encrypts, or TLS.

**Tell clients apart.** Everyone with the secret is the same principal; the id comes from the hello and is the client's own claim. A client with the secret can claim another's id and replace its connection, and the client replaced doesn't reconnect: it stays down until your application restarts it. It can also pass for the server: answer another client's dial, read its hello, whatever `authenticate:` would have checked included, and answer its calls. And the handshake doesn't name the server, so over plain TCP, or over TLS with certificates not checked against the name dialed, a client can be handed to a different server that holds the same secret and contract. A client can tell, if its servers' hellos differ: give `connect` an `authenticate:` that checks the server's hello (`%{site: "a"}`, say). The hello is under the server's proof, and is checked before the client sends its own, so a client that reached a different server says nothing more and dials again. It is only as good as the hello: a client with the secret can pass for any server and say any hello. Per-node certificates will fix this; RFC 9257 says the same of any key a group shares.

**Rate-limit connections by address.** `max_peers` (1,000) bounds how many connections there are, and `max_handshakes` (100) how many have not yet proven themselves, each for at most `handshake_timeout` (10 s). Someone who keeps 100 idle connections open, and opens them again as they are closed, can keep new clients out. Put a firewall or a private network in front of it.

**Keep the server's hello to itself.** The server proves itself first, so anyone who names the contract gets its welcome: its fingerprint and its hello. A wrong name is told `:wrong_contract`, so names can be guessed. Put nothing in a server's hello you'd mind a stranger reading.

**Change a secret by itself.** `secret:` takes a list, so a secret is changed with nothing stopping, but the steps are yours to do in order (docs/operations.md).

**Log every refusal.** Only the first call or cast refused on a connection is logged, as a warning, and only the first of your handlers on it to raise or give a reply the contract doesn't allow, as an error. The rest, and every refused hello, are `:telemetry` events: watch those for a peer that keeps trying.

## Where it runs for us

Between Loopyard's relays and its main application, inside Fly.io's private network, which WireGuard encrypts between machines. Plain TCP, a shared secret both sides prove, and a listener bound to the private address only.
