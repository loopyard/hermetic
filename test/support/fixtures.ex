defmodule Hermetic.Test.V1 do
  use Hermetic.Contract, name: :demo, version: 1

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

  def slow(ms) do
    if pid = :persistent_term.get({__MODULE__, :test}, nil), do: send(pid, {:slow_started, ms})
    Process.sleep(ms)
    :done
  end

  def boom, do: raise("boom")
  def lie, do: {:something, :else}
  def whoami(peer), do: {:you, peer.hello[:region]}

  def note(text) do
    if pid = :persistent_term.get({__MODULE__, :test}, nil), do: send(pid, {:note, text})
  end
end

defmodule Hermetic.Test.Client do
  @moduledoc false
  def revoke(host) do
    if pid = :persistent_term.get({__MODULE__, :test}, nil), do: send(pid, {:revoked, host})
  end
end

defmodule Hermetic.Test.ServerRouter do
  use Hermetic.Router, contract: Hermetic.Test.V1, role: :server

  call(:grant, Hermetic.Test.Server, :grant)
  call(:slow, Hermetic.Test.Server, :slow)
  call(:boom, Hermetic.Test.Server, :boom)
  call(:lie, Hermetic.Test.Server, :lie)
  call(:whoami, Hermetic.Test.Server, :whoami, peer: true)
  cast(:note, Hermetic.Test.Server, :note)
end

defmodule Hermetic.Test.ClientRouter do
  use Hermetic.Router, contract: Hermetic.Test.V1, role: :client

  cast(:revoke, Hermetic.Test.Client, :revoke)
end
