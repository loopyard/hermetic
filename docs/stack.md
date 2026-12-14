# The stack

Hermetic is a stack of layers. Each layer has one job, trusts the layer
under it for one thing, and is tested on its own (see
[testing.md](testing.md)). Top to bottom:

| layer | its job | module |
|---|---|---|
| peer | `call`, `cast`, `monitor`: one GenServer per connection, with heartbeats, reconnects and limits | `Hermetic`, `Hermetic.Peer` |
| router | which function answers which message | `Hermetic.Router` |
| contract | what may cross: every message, field and reply, with sizes, and a fingerprint of all of it | `Hermetic.Contract` |
| codec | bytes to terms and back, refusing anything the contract doesn't describe; never makes an atom | `Hermetic.Codec` |
| handshake | whether the two contracts match and what they share, who is who, and proof of the shared secret, tied to the connection under it | `Hermetic.Handshake` |
| link | whole frames, in order, capped in size, from one end to the other | `Hermetic.Transport` |

The layers above the link are the same whatever the link is. A peer in
the same BEAM goes through the same handshake, codec and contract as one
across an ocean. What changes is the link, and what keeps it private.

## Links, by how much you trust what's between

Pick the link by asking what you trust. Each one up the list trusts more
and does less.

**Same BEAM: call the function.** No Hermetic. If the code is in your
release and you trust it, a function call is the fastest and simplest
thing there is.

**Same BEAM, through the contract: `transport: :memory`.** For when you
want the boundary without the distance: a part that might move to its
own machine later, or tests of the layers above the link with nothing in
between to fail or wait on. Each end of a connection is a process;
frames are binaries copied between them. This is a pinky promise: the
two sides share a BEAM, so either can reach around the contract if it
wants (`:sys`, `:erlang.process_info`, a named process). Nothing stops
it. Use it with code you trust. It reaches one node only: nodes in an
Erlang cluster already trust each other completely, so between them use
Erlang's own messaging.

**Same machine, separate programs: `transport: :local`.** You trust the
machine and the user account, but not the other program: it runs as its
own OS process, can crash on its own, and reaches you only through the
contract. The link is a Unix socket in a folder only its owner can open,
so the operating system decides who can reach it. Not encrypted;
nothing leaves the machine. Add a `secret:` to prove which program
answered.

**Same machine, over a port: `transport: :tcp` on loopback.** Like
`:local`, but any user on the machine can open a port on loopback, so
the folder's protection is gone. Use a `secret:`. Prefer `:local` where
both sides can share a folder.

**Across a network, LAN included: `transport: :ssl`.** You trust nothing
between the two machines. TLS 1.3 (only: Hermetic refuses older) encrypts, the certificate says who the
server is, and the handshake's proof is bound to the TLS session, so a
relay in the middle can't pass it on.

**Across a network that encrypts already: `transport: :tcp,
unencrypted: :network_encrypts`.** WireGuard, Fly's private network. The
encryption is the network's, and you are saying so. Without that option,
plain TCP off loopback is refused.

## Where encryption goes

Encryption is part of the link, under everything else. TLS wraps the
socket; the handshake reads keying material from the TLS session to tie
its proof to it (`Hermetic.Transport.binding/1`); nothing above notices.
That's how a stronger link can be added later (mutual TLS, a
WebSocket for networks that only carry HTTPS) without changing a
contract, a router or a test above the link.

## Telling which is which

`Hermetic.info/1` gives each peer's `link:`, `:memory`, `:local`,
`:tcp` or `:ssl`, so an application can show which peers share its
BEAM, which share its machine, and which are elsewhere.
