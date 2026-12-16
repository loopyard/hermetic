# Running it

Things you meet after the first deploy: changing certificates and secrets, taking a machine's access away, and what gets logged.

## Give each machine a certificate

Make the root once, where its key will stay. Issue one identity for the server and one for each machine.

```elixir
authority = Hermetic.Authority.new("coffee")
File.write!("authority.pem", Hermetic.Authority.to_pem(authority))   # keep this safe

hq = Hermetic.Authority.issue(authority, "hq", :server)
shop = Hermetic.Authority.issue(authority, "main-street")
File.write!("main-street.pem", Hermetic.Authority.to_pem(shop))       # goes to that machine
```

On each machine, read it back and pass it as `identity:`. A function
(here `{m, f, a}`) is read in the connection's own process when it starts,
so the private key never sits in the supervisor's child spec:

```elixir
defmodule Shop.Keys do
  def identity do
    {:ok, identity} = Hermetic.Authority.from_pem(File.read!("main-street.pem"))
    identity
  end
end

{Hermetic.Client, name: Coffee.HQ, identity: {Shop.Keys, :identity, []}, ...}
```

An identity file holds that machine's private key. Move it the way you would move a password. The root's key can sign an identity for any name, so it should exist in one place.

## Take a machine's access away

Refuse its name in `authenticate:`, and stop its connection if it has one.

```elixir
authenticate: fn _hello, %{name: name} ->
  if name in revoked(), do: {:error, :revoked}, else: {:ok, name}
end
```

```elixir
if peer = Hermetic.whereis(listener, "main-street"), do: Hermetic.stop(peer)
```

There is no revocation list to publish. The server decides on every connection.

A name covers every certificate that machine has ever been issued. To refuse one certificate and keep the machine (its key leaked, and you have since renewed it), refuse by fingerprint. `authenticate:` is given `fingerprint` beside `name`, and `Hermetic.Authority.fingerprint/1` gives the same value for a certificate you hold.

## Certificates don't expire unless you ask

`issue/4` and `new/2` take `days:`. Without it a certificate has no end date, so nothing stops working on a day nobody remembered. If your policy needs expiry, set it and renew before the date, as below.

## Renew a machine's certificate over its own connection

The private key never leaves the machine. Add a clause to the server's handler:

```elixir
def handle_call({:renew, public}, peer) when is_binary(public) and byte_size(public) <= 65 do
  {:issued, Hermetic.Authority.certify(authority(), peer.id, public)}
end
```

The machine makes a new key and sends the public half. The certificate that comes back is plain data like any reply, so the machine checks it is a binary before it keeps it.

```elixir
%{key: key, public: public} = Hermetic.Authority.key()
{:ok, {:issued, certificate}} = Hermetic.call(Coffee.HQ, {:renew, public})
identity = Hermetic.Authority.identity(certificate, key, Shop.Keys.identity().authority)
# store it where Shop.Keys.identity/0 reads it, then restart the client
```

The server signs it for the name the connection was authenticated as, `peer.id`. Never sign for a name the machine asks for.

The old certificate keeps working until you refuse its fingerprint, so there is no moment without one.

## Change the root with nothing stopping

Every end can trust more than one root. Use that to overlap the old and the new.

1. Make the new root. Give every machine and the server both roots with `Hermetic.Authority.trust(identity, new_root.certificate)`. Nothing else changes yet.
2. Issue new identities from the new root, each still trusting the old one, and move machines over one at a time (renewal above does this without a visit).
3. Move the server to an identity from the new root. Machines on either root still reach it.
4. When nothing is left on the old root, drop it from every identity.

A test in `test/authority_test.exs` walks these four steps over real connections.

## Change a shared secret with nothing stopping

`secret:` takes a list. A server proves itself with the first. A client accepts a server that proves itself with any secret in its list.

1. Give every client `secret: [new, old]`.
2. Change the server to `secret: new`.
3. Change every client to `secret: new`.

Do them in that order. A client that only knows the old secret can't reach a server that has moved on.

Don't leave step 3 for later. While any client still lists the old secret, whoever holds that secret can pose as the server to that client, read what it says when it connects, and tell it to stop for good. If the old secret is being changed because it leaked, step 3 is the one that ends the leak.

Give it as `{module, function, arguments}`, or a function of no arguments, that returns the secret or the list: `secret: {System, :fetch_env!, ["RELAY_SECRET"]}`. Each process that proves with it calls it as it starts, so the child spec your supervisor holds, and prints in its reports, has no secret in it. A secret given as the value itself is in that child spec. `identity:` takes a function the same way.

A secret must be random bytes, such as `:crypto.strong_rand_bytes(32)`, not a passphrase. Anyone who can reach the port is shown a proof they can test guesses against, so a guessable secret can be guessed. A list with an empty entry, as from an environment variable that isn't set, is refused at start.

## What gets logged

Hermetic logs through Elixir's `Logger`, which writes to the console unless your application sends it elsewhere. It never opens a file of its own.

A peer can't make it log without limit. The first message a connection has refused is logged, and so is the first of your handlers on it to raise or give a reply that is not plain data; after that they are counted. Every refusal is also a `:telemetry` event, which is the place to watch for a peer that keeps trying.

## Limits, and what happens at each

Every table and queue has a limit, so nothing a peer does can make a connection grow without end.

| Option | Default | Past it |
|---|---|---|
| `max_peers` | 1,000 | A new connection is turned away |
| `max_handshakes` | 100 | A connection that hasn't proven itself yet, or whose client has not yet said `:here`, is turned away |
| `handshake_timeout` | 10 s | A connection still not proven, or proven and with no `:here` from its client, is closed |
| `max_calls` | 100 | A call from the other side is answered `:busy`; its caller is given `{:remote, :busy}` |
| `max_casts` | 1,000 | Your `cast/3` returns `:busy`; a peer that ignores it is closed |
| `max_cast_bytes` | 16 MB, or `max_frame_bytes` if that is more | Your `cast/3` returns `:busy` (one bigger than it all is `{:invalid, :too_big}`); a peer that ignores it is closed |
| `max_waiting` | 10,000 | Your `call/3` (or `sync/2`) returns `:busy` |
| `max_send_queue_bytes` | 8 MB, or `max_frame_bytes` if that is more | Your `call/3` or `cast/3` returns `:busy`, nothing queued; replies, acknowledgements and heartbeats are queued anyway, and past twice it the connection is closed as `:overloaded` |
| `send_timeout` | `dead_after_ms` (45 s) | A write the other side doesn't take is given up, and the connection ends. Over TCP, TLS and `:local`, a frame is written 64 KB at a time, so this is a limit on each 64 KB and not on a whole frame |
| `call_handler_timeout` | 60 s | A handler of the other side's call is stopped, and its caller told `:timeout`; sooner if the caller's own time runs out, then without a word |
| `cast_handler_timeout` | 60 s | A cast handler still running ends the connection as `:stuck`; the sender gets its unacknowledged casts back |
| `max_frame_bytes` | 1 MB | The connection is closed. Each side tells the other its limit in the handshake, so a peer running Hermetic doesn't get there: its `call/3` or `cast/3` of more than this side reads returns `{:invalid, :too_big}`, and its reply of more is `:bad_reply` to the caller here |
| `shutdown_grace_ms` | 5 s | Handlers still running at a stop are killed |

Both sides announce `max_casts` and `max_cast_bytes` in the handshake, under its proof, and each keeps to the smaller of the two sides' limits, so a cast window is never more than either side allows. Writes are a writer process's, one per connection: a peer is never blocked in a write, and a side that stops reading costs the other at most its send queue, then `send_timeout`.

A big frame on a slow link is not a dead connection. Over TCP, TLS and `:local` the writer writes a frame 64 KB at a time, so `send_timeout` is spent on each 64 KB: no write, the frame's own or a heartbeat's after it, waits on more than one slice to drain. The reader counts bytes of a frame still on its way as heard, so `dead_after_ms` is how long nothing at all arrives, not how long a frame takes. A 96 MB frame on a 1 Mbit/s uplink takes over twelve minutes and stays up; a reader that stops reading is still cut off within `send_timeout`, and a link that goes silent within `dead_after_ms`. A handler stopped at its time is a `[:hermetic, :handler, :timeout]` event.

When a listener or a connection stops, every process it started stops with it. A test starts a busy listener, stops it, and checks that nothing is left running.
