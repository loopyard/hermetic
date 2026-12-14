defmodule Hermetic.LayersTest do
  @moduledoc """
  The library is three parts that could be three packages. This holds the
  code to it, by what each compiled module calls:

    * the contract (what may be said) calls nothing of the connection;
    * the link (what carries frames) calls nothing of the contract or
      the connection;
    * the rules (casts, the listener's registry) call nothing at all.

  Only the connection (Peer, Listener, Handshake) knows the other two.
  """
  use ExUnit.Case, async: true

  @contract [Hermetic.Contract, Hermetic.Codec, Hermetic.Canonical, Hermetic.Router]
  @rules [Hermetic.Calls, Hermetic.Casts, Hermetic.Listener.Registry, Hermetic.Frame]
  @connection [Hermetic, Hermetic.Peer, Hermetic.Listener, Hermetic.Handshake, Hermetic.Callback]

  defp ours do
    {:ok, modules} = :application.get_key(:hermetic, :modules)
    modules
  end

  defp link, do: Enum.filter(ours(), &String.starts_with?(inspect(&1), "Hermetic.Transport"))

  # The modules of ours a module calls, read from its compiled code: the
  # .beam on the code path, not what is loaded, which under `mix test
  # --cover` is cover's instrumented copy (`:code.which/1` says
  # `:cover_compiled`, and there is no file).
  defp calls(module) do
    {^module, beam, _file} = :code.get_object_code(module)
    {:ok, {^module, [imports: imports]}} = :beam_lib.chunks(beam, [:imports])
    for({m, _f, _a} <- imports, m != module, m in ours(), uniq: true, do: m)
  end

  defp calls(modules, into), do: for(m <- modules, c <- calls(m), c in into, do: {m, c})

  test "the contract calls nothing of the connection, the link, or the rules" do
    assert calls(@contract, @connection ++ link() ++ @rules) == []
  end

  test "the link calls nothing of the contract, the connection, or the rules" do
    assert link() != []
    assert calls(link(), @contract ++ @connection ++ @rules) == []
  end

  test "the rules call nothing of ours" do
    assert for(m <- @rules, c <- calls(m), do: {m, c}) == []
  end

  test "the connection is what joins them" do
    assert calls([Hermetic.Peer, Hermetic.Handshake], @contract) != []
    assert calls([Hermetic.Peer, Hermetic.Handshake], link()) != []
  end
end
