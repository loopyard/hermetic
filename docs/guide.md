# Using Hermetic between two applications

This is how we use it between Loopyard's relays and its main server. The
names are generic; the shape is the one in production.

## 1. Put the contract in a package both depend on

The contract is the one thing both sides must hold byte for byte. Keep one
copy, in a small Mix project both applications depend on by path (in a
monorepo) or by git ref:

    packages/relay_protocol/
      mix.exs                      # depends on :hermetic
      lib/relay/protocol.ex

```elixir
defmodule Relay.Protocol do
  use Hermetic.Contract

  # Who a relay says it is. Checked before authenticate sees it.
  hello [node: {:string, max: 64}, region: {:optional, {:string, max: 32}}], from: :client

  call :grant, [key: {:string, max: 64}],
    from: :client,
    reply: [granted: [expires_at: :integer], refused: []]

  call :refresh, [keys: {:list, {:string, max: 64}, max: 10_000}],
    from: :client,
    reply: [grants: [grants: {:list, {:map, [key: {:string, max: 64}, expires_at: :integer]}, max: 10_000}]]

  cast :revoke, [key: {:string, max: 64}], from: :server
end
```

Give every string and list a `max:`. Defaults exist (64 KB, 1,000 items),
but you know your data and they don't.

A contract has no version number. To grow it, add messages: peers built
before and after share the rest, and a message one side doesn't have is
`{:error, :not_shared}` on the side that tries to send it. See
[evolving.md](evolving.md).

## 2. The side that listens

```elixir
defmodule Mothership.Router do
  use Hermetic.Router, contract: Relay.Protocol, role: :server

  call :grant, Mothership.Grants, :grant
  call :refresh, Mothership.Grants, :refresh
end

defmodule Mothership.Grants do
  @spec grant(String.t()) :: Relay.Protocol.grant_reply()
  def grant(key) do
    case Places.until(key) do
      nil -> :refused
      until -> {:granted, until}
    end
  end

  def refresh(keys), do: {:grants, Places.still_granted(keys)}

  # Tell every connected relay at once. One that's down finds out at its
  # next refresh: a cast is never kept for later.
  def revoke(key), do: Hermetic.broadcast(Mothership.Relays, {:revoke, key})
end
```

A route names a message and the plain function that answers it, which
gets the message's fields as arguments. When the router compiles, every
message the relays may send has exactly one route, and each route is to a
message they may send; a mistake is an error at that route's line. A
behaviour with `handle_call/2` clauses can't be checked like that: a clause
left out is a `FunctionClauseError` the first time a relay sends the
message. And the functions stay ordinary ones, in the modules that own the
work, called and tested without Hermetic; a route with `peer: true` also
gets the peer, for the handlers that need to know who is asking. The
router depends on its handlers only at run time: editing `Mothership.Grants`
never recompiles it. A route to a function that doesn't exist, or of the
wrong arity, is a warning once `Mothership.Grants` compiles, which
`--warnings-as-errors` turns into a failed build.

Each contract has types for what it says: `Relay.Protocol.message()` is
every message as you send it
(`{:grant, String.t()} | {:refresh, [String.t()]} | {:revoke, String.t()}`),
and each call has its own reply type, `Relay.Protocol.grant_reply()`
(`{:granted, integer()} | :refused`), for a handler's `@spec`.

```elixir
# In the application's children:
{Hermetic.Listener,
 name: Mothership.Relays,
 contract: Relay.Protocol,
 router: Mothership.Router,
 port: 4900,
 ip: "fly-local-6pn",
 secret: {System, :fetch_env!, ["RELAY_SECRET"]},
 authenticate: fn hello -> {:ok, hello.node} end}
```

`secret:` is given as `{module, function, arguments}`, as `:ssl` takes a
password: the supervisor's child spec holds that, and the listener calls it
when it starts. Given as the secret itself, it would sit in the child spec,
where `:sys.get_status/1` and a supervisor's report can print it.

`ip:` binds to one address; on Fly, `fly-local-6pn` is the private network
only. That network encrypts between machines already, and Hermetic encrypts
anyway: with no `transport:` the link is TLS 1.3, proven by the secret, so a
mistake in the network's setup doesn't put anything on the wire in the clear.
(`transport: :tcp, network_encrypts: true` turns that off, for a
network you trust to encrypt.) `authenticate:` runs after the secret is proven and the hello
checked; the id it gives names the connection, and it may also give
assigns (`{:ok, id, %{tier: :paid}}`) that handlers routed with `peer: true`
receive as `peer.assigns`.

## 3. The side that dials

```elixir
{Hermetic.Client,
 name: Relay.Mothership,
 contract: Relay.Protocol,
 router: Relay.Router,
 host: "mothership.internal",
 port: 4900,
 secret: {System, :fetch_env!, ["RELAY_SECRET"]},
 hello: %{node: System.fetch_env!("FLY_MACHINE_ID"), region: System.get_env("FLY_REGION")}}
```

It connects in the background and reconnects for as long as it runs.
Calls while it's down answer `{:error, :disconnected}` at once, and one cut off
on its way is `{:error, :interrupted}`: the first never left, the second may
have been granted, which here doesn't matter, since granting twice is harmless:

```elixir
case Hermetic.call(Relay.Mothership, {:grant, key}, 3_000) do
  {:ok, {:granted, until}} -> remember(key, until)
  {:ok, :refused} -> refuse(key)
  {:error, _why} -> use_what_we_had(key)
end
```

Write that last line first. The useful question is never "did it work",
it's "what do we do while it doesn't".

To react to the connection coming and going, watch it. The first message
arrives at once with how it is now, and each one after carries the
reference `watch/1` gave:

```elixir
def init(_) do
  {:ok, %{mothership: Hermetic.watch(Relay.Mothership)}}
end

def handle_info({:hermetic, ref, :up}, %{mothership: ref} = state),
  do: {:noreply, refresh_everything(state)}

def handle_info({:hermetic, _ref, _down}, state), do: {:noreply, state}
```

A watch by name goes on when the client's supervisor starts it again.

## 4. Testing

Test the real path: start a `Hermetic.Listener` with a router of your own
in the test, and point the real client at it. Hand the test process to your
handlers through assigns rather than a global:

```elixir
test "a revoke closes the server at once" do
  test = self()
  secret = :crypto.strong_rand_bytes(32)

  listener =
    start_supervised!(
      {Hermetic.Listener,
       contract: Relay.Protocol, router: FakeMothership.Router, port: 0, secret: secret,
       authenticate: fn hello -> {:ok, hello.node, %{test: test}} end}
    )

  # The client as the application starts it, pointed at the test's
  # listener on loopback.
  start_supervised!(
    {Hermetic.Client,
     name: Relay.Mothership, contract: Relay.Protocol, router: Relay.Router,
     host: "127.0.0.1", port: Hermetic.address(listener), secret: secret,
     hello: %{node: "test", region: "sjc"}}
  )
  # ...
  {:ok, 1} = Hermetic.broadcast(listener, {:revoke, key})
end
```

Then stop the listener mid-test, as a deploy would, and check the client
carries on with what it knew.

## 5. Deploying

Deploy in any order: peers with different contracts speak what they
share (see [evolving.md](evolving.md)). Keep the port off the public
internet: on Fly, no `[[services]]` entry for it.
