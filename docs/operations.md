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

On each machine, read it back and pass it as `identity:`.

```elixir
{:ok, identity} = Hermetic.Authority.from_pem(File.read!("main-street.pem"))
Hermetic.connect(identity: identity, ...)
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
if peer = Hermetic.whereis(listener, "main-street"), do: GenServer.stop(peer)
```

There is no revocation list to publish. The server decides on every connection.

## Certificates don't expire unless you ask

`issue/4` and `new/2` take `days:`. Without it a certificate has no end date, so nothing stops working on a day nobody remembered. If your policy needs expiry, set it and renew before the date, as below.

## Renew a machine's certificate over its own connection

The private key never leaves the machine. Add a call to your contract:

```elixir
call :renew, [public: {:binary, max: 65}], from: :client, reply: [issued: [certificate: {:binary, max: 2_048}]]
```

The machine makes a new key and sends the public half.

```elixir
%{key: key, public: public} = Hermetic.Authority.key()
{:ok, {:issued, certificate}} = Hermetic.call(hq, {:renew, public})
identity = Hermetic.Authority.identity(certificate, key, old_identity.authority)
# store it, then restart the connection with identity: identity
```

The server signs it for the name the connection was authenticated as. Never sign for a name the machine asks for.

```elixir
def renew(public, peer), do: {:issued, Hermetic.Authority.certify(authority(), peer.id, public)}
```

The old certificate keeps working until you refuse it, so there is no moment without one.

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

## What gets logged

Hermetic logs through Elixir's `Logger`, which writes to the console unless your application sends it elsewhere. It never opens a file of its own.

A peer can't make it log without limit. The first message a connection has refused is logged, and after that they are counted. Every refusal is also a `:telemetry` event, which is the place to watch for a peer that keeps trying.
