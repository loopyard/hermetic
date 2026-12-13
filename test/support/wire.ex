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

  @doc "What a client offers for `contracts`: `[{version, fingerprint}]`."
  def offer(contracts),
    do:
      for(c <- List.wrap(contracts), do: {c.__hermetic__(:version), c.__hermetic__(:fingerprint)})

  @doc "The client's first frame."
  def hello(name, offer, nonce \\ :crypto.strong_rand_bytes(32)),
    do: {:hello, 1, name, offer, nonce}

  def send_term(s, term), do: :gen_tcp.send(s, :erlang.term_to_binary(term))

  def recv_term(s, timeout \\ 1_000) do
    with {:ok, frame} <- :gen_tcp.recv(s, 0, timeout), do: {:ok, :erlang.binary_to_term(frame)}
  end

  @doc """
  A client by hand, holding no secret: says hello, and when welcomed
  sends `hello` with its proof (nil unless `proof:` says otherwise).
  Gives the socket and what the server said last: `:ready`, or
  `{:refused, reason}` at either step.

  Options: `contract:` (whose name and version to offer), `name:`,
  `offer:`, `first:` (a whole first frame instead), `hello:`, `proof:`.
  """
  def handshake(port, opts) do
    contract = Keyword.get(opts, :contract)
    name = Keyword.get_lazy(opts, :name, fn -> contract.__hermetic__(:name) end)
    offer = Keyword.get_lazy(opts, :offer, fn -> offer(contract) end)
    first = Keyword.get(opts, :first, hello(name, offer))

    s = open(port)
    :ok = send_term(s, first)

    case recv_term(s) do
      {:ok, {:welcome, _version, _hello, _nonce, _mac}} ->
        bytes = :erlang.term_to_binary(Keyword.get(opts, :hello, %{}))
        :ok = send_term(s, {:proof, Keyword.get(opts, :proof), bytes})

        case recv_term(s) do
          {:ok, answer} -> {s, answer}
          error -> {s, error}
        end

      {:ok, other} ->
        {s, other}
    end
  end

  @doc "As a server by hand: read the client's hello, welcome it, read its proof."
  def welcome(s, version \\ 1, hello \\ %{}) do
    {:ok, {:hello, 1, _name, _offer, _nonce}} = recv_term(s, :infinity)

    welcome =
      {:welcome, version, :erlang.term_to_binary(hello), :crypto.strong_rand_bytes(32), nil}

    :ok = send_term(s, welcome)
    {:ok, {:proof, _mac, _hello}} = recv_term(s, :infinity)
    :ok
  end
end
