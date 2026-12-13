# Security

What Hermetic protects against, what it doesn't, and why.

## Who we assume is out there

**Someone on the same network who doesn't hold the secret.** They can open connections, send any bytes, and pretend to be a server a client might dial. Hermetic is built to make them useless.

**A client that holds the secret but is broken or compromised.** It can send anything the contract allows, as often as it likes. Hermetic limits what that costs you; it can't stop it from saying allowed things.

**Someone on the path who can read or change traffic.** Plain TCP doesn't stop them. TLS does. See "What it doesn't do".

## What a stranger can't do

**Make your code run.** Every frame is decoded with `[:safe]` (no atoms that don't already exist) and checked against the contract before any handler sees it: the message must be one the contract describes, from the side that may send it, with every field the right type and within its size. Process ids, references, ports and functions are never a contract type, so they never get through.

**Get past the handshake without the secret.** With `secret:`, the server proves it holds the secret first, then the client. Each proof is an HMAC-SHA256 over everything said in the handshake: both random nonces, both hellos, the contract's name, version and fingerprint, with a label for each side. The secret never crosses the wire. A proof recorded from one handshake fails in the next, because the nonces differ. A client never sends anything to a server that couldn't prove itself, so a fake server learns nothing.

**Exhaust memory before saying who they are.** Frames have a size cap (1 MB by default, `max_frame:`). Compressed terms are refused before decoding, because `binary_to_term` inflates them regardless of `[:safe]`: a 194 KB frame became 200 MB in testing. Lists are walked with a bound, and improper lists and deeply nested hellos are refused rather than raising. A hello that the contract describes is checked before your `authenticate:` sees it.

**Hang a slot forever.** The handshake has a five-second limit at each step, the TLS handshake included.

**Stop the listener accepting.** Accepting a connection never waits on it: over TLS the TLS handshake runs in that connection's own process, so a connection that says nothing, or a port scan that connects and leaves, holds up no one else. The kernel queues up to `backlog` (1,024) connections waiting to be accepted.

**Wedge a peer by not reading.** A write that can't finish within `send_timeout` (`dead_after`, 45 s) closes the connection, so a peer that stops reading is declared gone, and its callers told, instead of holding the process in a write.

## What a client with the secret can't do

**Call anything not in the contract,** or send a reply that isn't one of the call's replies.

**Run unbounded work.** At most `max_calls` (100) of its calls are handled at once; past that it's told `:busy`. Casts are handled one at a time; if more than `max_casts` (1,000) are waiting, the connection is closed as `:overloaded` instead of letting them fill memory.

**Speak alongside its replacement.** When a second connection claims the same id, the older one is told it was replaced and closed.

## What it doesn't do

**Encrypt.** Over `transport: :tcp`, everything after the handshake is readable and changeable by someone on the path, who could also take over the connection. Run plain TCP only inside a network that already encrypts (WireGuard, Fly's private network). Elsewhere, use `transport: :ssl` with certificates you verify.

**Tell clients apart.** Everyone with the secret is the same principal; the id comes from the hello and is the client's own claim. A client with the secret can claim another's id and replace its connection. Per-node certificates will fix this.

**Rate-limit connections.** `max_peers` (1,000) bounds how many there are, including ones mid-handshake, so a flood of connections that never finish their hello can fill it for a few seconds at a time. Put a firewall or a private network in front of it.

**Rotate secrets gracefully.** One secret per side, so changing it means changing both together.

**Quiet a noisy peer's logs.** Every refused message is logged once.

## Where it runs for us

Between Loopyard's relays and its main application, inside Fly.io's private network, which WireGuard encrypts between machines. Plain TCP, a shared secret both sides prove, and a listener bound to the private address only.
