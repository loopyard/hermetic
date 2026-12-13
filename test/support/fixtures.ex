defmodule Hermetic.Test.V1 do
  use Hermetic.Contract, name: :demo, version: 1

  hello(
    [
      id: {:optional, {:string, max: 32}},
      region: {:optional, {:string, max: 32}},
      token: {:optional, {:string, max: 64}}
    ],
    from: :client
  )

  call(:grant, [host: {:string, max: 64}],
    from: :client,
    reply: [granted: [until: :integer], refused: []]
  )

  call(:slow, [ms: {:integer, min: 0, max: 5_000}], from: :client, reply: [done: []])
  call(:boom, [], from: :client, reply: [done: []])
  call(:lie, [], from: :client, reply: [done: []])
  call(:whoami, [], from: :client, reply: [you: [region: {:optional, :string}]])
  cast(:note, [text: :string], from: :client)
  cast(:revoke, [host: {:string, max: 64}], from: :server)
end

defmodule Hermetic.Test.V2 do
  use Hermetic.Contract, name: :demo, version: 2

  hello(
    [
      id: {:optional, {:string, max: 32}},
      region: {:optional, {:string, max: 32}},
      token: {:optional, {:string, max: 64}}
    ],
    from: :client
  )

  call(:grant, [host: {:string, max: 64}, region: :string],
    from: :client,
    reply: [granted: [until: :integer], refused: []]
  )

  call(:slow, [ms: {:integer, min: 0, max: 5_000}], from: :client, reply: [done: []])
  call(:boom, [], from: :client, reply: [done: []])
  call(:lie, [], from: :client, reply: [done: []])
  call(:whoami, [], from: :client, reply: [you: [region: {:optional, :string}]])
  cast(:note, [text: :string], from: :client)
  cast(:revoke, [host: {:string, max: 64}], from: :server)
end

defmodule Hermetic.Test.Server do
  @moduledoc false
  def grant("nope.example"), do: :refused
  def grant(host), do: {:granted, byte_size(host)}
  def grant(host, _region), do: {:granted, byte_size(host) * 10}

  # The test that set this connection up, from the assigns its
  # authenticate gave (see `Hermetic.listen/1`).
  def slow(ms, peer) do
    tell(peer, {:slow_started, ms})
    Process.sleep(ms)
    :done
  end

  def boom, do: raise("boom")
  def lie, do: {:something, :else}
  def whoami(peer), do: {:you, peer.hello[:region]}

  def note(text, peer), do: tell(peer, {:note, text})

  defp tell(peer, message), do: if(pid = peer.assigns[:test], do: send(pid, message))
end

defmodule Hermetic.Test.Client do
  @moduledoc false
  # The test that dialed, from the assigns it connected with.
  def revoke(host, peer), do: if(pid = peer.assigns[:test], do: send(pid, {:revoked, host}))
end

defmodule Hermetic.Test.ServerRouter do
  use Hermetic.Router, contract: Hermetic.Test.V1, role: :server

  call(:grant, Hermetic.Test.Server, :grant)
  call(:slow, Hermetic.Test.Server, :slow, peer: true)
  call(:boom, Hermetic.Test.Server, :boom)
  call(:lie, Hermetic.Test.Server, :lie)
  call(:whoami, Hermetic.Test.Server, :whoami, peer: true)
  cast(:note, Hermetic.Test.Server, :note, peer: true)
end

defmodule Hermetic.Test.ClientRouter do
  use Hermetic.Router, contract: Hermetic.Test.V1, role: :client

  cast(:revoke, Hermetic.Test.Client, :revoke, peer: true)
end

defmodule Hermetic.Test.Greeting do
  use Hermetic.Contract, name: :greeting, version: 1

  hello([id: {:string, max: 16}, region: {:optional, {:string, max: 8}}], from: :client)
  hello([site: {:string, max: 16}], from: :server)

  call(:me, [], from: :client, reply: [you: [id: :string, tier: {:one_of, [:free, :paid]}]])
  cast(:shout, [text: {:string, max: 16}], from: :client)
end

defmodule Hermetic.Test.Greeter do
  @moduledoc false
  def me(peer), do: {:you, peer.id, peer.assigns.tier}

  def shout(text, peer) do
    Process.sleep(peer.assigns[:shout_ms] || 0)
    if pid = peer.assigns[:test], do: send(pid, {:shouted, text})
  end
end

defmodule Hermetic.Test.GreetingRouter do
  use Hermetic.Router, contract: Hermetic.Test.Greeting, role: :server

  call(:me, Hermetic.Test.Greeter, :me, peer: true)
  cast(:shout, Hermetic.Test.Greeter, :shout, peer: true)
end
