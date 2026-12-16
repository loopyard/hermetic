defmodule Hermetic.Test.ServerHandler do
  @moduledoc false
  # What the tests' listeners answer with: the protocol "demo".
  @behaviour Hermetic.Handler

  @impl true
  def handle_call({:grant, "nope.example"}, _peer), do: :refused

  # Version 2 of the protocol says where: its grants are ten times as long.
  def handle_call({:grant, host}, _peer) when is_binary(host) and byte_size(host) <= 64,
    do: {:granted, byte_size(host)}

  def handle_call({:grant, host, region}, %{version: 2})
      when is_binary(host) and byte_size(host) <= 64 and is_binary(region),
      do: {:granted, byte_size(host) * 10}

  # The test that set this connection up, from the assigns its
  # authenticate gave (see `Hermetic.listen/1`).
  def handle_call({:slow, ms}, peer) when is_integer(ms) and ms in 0..5_000 do
    tell(peer, {:slow_started, ms})
    # A handler that takes `ms` to answer: the work, not a wait.
    Process.sleep(ms)
    :done
  end

  def handle_call(:boom, _peer), do: raise("boom")
  # A reply that is not plain data: its caller is told :bad_reply.
  def handle_call(:lie, _peer), do: {:something, self()}
  def handle_call(:whoami, peer), do: {:you, peer.hello[:region]}
  def handle_call(:version, peer), do: {:version, peer.version}
  # A FunctionClauseError of a function it calls, not its own, unless
  # `what` is :something.
  def handle_call({:deeper, what}, _peer), do: deeper(what)

  @impl true
  def handle_cast({:note, text}, peer) when is_binary(text), do: tell(peer, {:note, text})

  defp deeper(:something), do: :ok

  defp tell(peer, message), do: if(pid = peer.assigns[:test], do: send(pid, message))
end

defmodule Hermetic.Test.ClientHandler do
  @moduledoc false
  # The test that dialed, from the assigns it connected with.
  @behaviour Hermetic.Handler

  @impl true
  def handle_cast({:revoke, host}, peer) when is_binary(host) and byte_size(host) <= 64,
    do: if(pid = peer.assigns[:test], do: send(pid, {:revoked, host}))
end

defmodule Hermetic.Test.Greeter do
  @moduledoc false
  # The protocol "greeting": a listener whose `authenticate:` names the
  # client and gives it a tier.
  @behaviour Hermetic.Handler

  @impl true
  def handle_call(:me, peer), do: {:you, peer.id, peer.assigns.tier}

  @impl true
  def handle_cast({:shout, text}, peer) when is_binary(text) and byte_size(text) <= 16 do
    # A handler that takes `shout_ms` to handle: the work, not a wait.
    Process.sleep(peer.assigns[:shout_ms] || 0)
    if pid = peer.assigns[:test], do: send(pid, {:shouted, text})
  end
end
