defmodule Hermetic.Test.Wire do
  @moduledoc """
  Hermetic's handshake by hand, for tests that say what a real peer never
  would. One copy, so a change to the handshake is a change here.
  """

  @doc "A socket to `port`, framed as Hermetic frames it."
  def open(port) do
    {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, packet: 4, active: false])
    s
  end

  @doc "A contract's fingerprint, as a client sends it."
  def print(contract), do: contract.__hermetic__(:fingerprint)

  @doc "The client's first frame."
  def hello(name, print, nonce \\ :crypto.strong_rand_bytes(32)),
    do: {:hello, 2, name, print, nonce}

  def send_term(s, term), do: :gen_tcp.send(s, :erlang.term_to_binary(term))

  def recv_term(s, timeout \\ 1_000) do
    with {:ok, frame} <- :gen_tcp.recv(s, 0, timeout), do: {:ok, :erlang.binary_to_term(frame)}
  end

  @doc """
  A client by hand, holding no secret: says hello, and when welcomed
  sends `hello` (and `shape:`, nil by default) with its proof (nil unless
  `proof:` says otherwise). Gives the socket and what the server said
  last: `{:ready, shape}` (its shape decoded, its proof dropped), or
  `{:refused, reason}` at either step.

  Options: `contract:` (whose name and fingerprint to send), `name:`,
  `print:`, `first:` (a whole first frame instead), `hello:`, `shape:`,
  `proof:`.
  """
  def handshake(port, opts) do
    contract = Keyword.get(opts, :contract)
    name = Keyword.get_lazy(opts, :name, fn -> contract.__hermetic__(:name) end)
    print = Keyword.get_lazy(opts, :print, fn -> print(contract) end)
    first = Keyword.get(opts, :first, hello(name, print))

    s = open(port)
    :ok = send_term(s, first)

    case recv_term(s) do
      {:ok, {:welcome, _print, _hello, _nonce, _mac}} ->
        bytes =
          :erlang.term_to_binary({Keyword.get(opts, :hello, %{}), Keyword.get(opts, :shape)})

        :ok = send_term(s, {:proof, Keyword.get(opts, :proof), bytes})

        case recv_term(s) do
          {:ok, {:ready, shape, _mac}} -> {s, {:ready, :erlang.binary_to_term(shape)}}
          {:ok, answer} -> {s, answer}
          error -> {s, error}
        end

      {:ok, other} ->
        {s, other}
    end
  end

  @doc """
  As a server by hand: read the client's hello, welcome it with the same
  fingerprint, read its proof. The test sends `ready/1` after.
  """
  def welcome(s, hello \\ %{}) do
    {:ok, {:hello, 2, _name, print, _nonce}} = recv_term(s, :infinity)

    welcome =
      {:welcome, print, :erlang.term_to_binary(hello), :crypto.strong_rand_bytes(32), nil}

    :ok = send_term(s, welcome)
    {:ok, {:proof, _mac, _bytes}} = recv_term(s, :infinity)
    :ok
  end

  @doc "A server's `:ready`, unproven: with `shape` when fingerprints differ."
  def ready(shape \\ nil), do: {:ready, :erlang.term_to_binary(shape), nil}
end
