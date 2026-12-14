defmodule Hermetic.EncryptedTest do
  @moduledoc """
  TLS with no certificates to issue: the listener makes its own, nobody
  checks it, and the shared secret, tied to the TLS session, is what
  proves each end (formal/handshake, the `tls-noverify` variant).
  """
  use ExUnit.Case, async: true

  alias Hermetic.Test.{Greeting, GreetingRouter}

  @secret String.duplicate("s", 32)

  defp listen(opts) do
    Hermetic.listen(
      [
        contract: Greeting,
        router: GreetingRouter,
        transport: :ssl,
        ip: "127.0.0.1",
        port: 0,
        hello: %{site: "here"},
        authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end
      ] ++ opts
    )
  end

  defp connect(listener, opts) do
    Hermetic.connect(
      [
        contract: Greeting,
        transport: :ssl,
        host: "127.0.0.1",
        port: Hermetic.port(listener),
        hello: %{id: "runner"}
      ] ++ opts
    )
  end

  defp up(peer) do
    Hermetic.monitor(peer)

    receive do
      {:hermetic, ^peer, :up} -> :up
      {:hermetic, ^peer, {:down, why}} -> {:down, why}
    after
      1_500 -> :nothing
    end
  end

  test "a secret is all it takes: no certificate on either side" do
    {:ok, listener} = listen(secret: @secret)
    {:ok, peer} = connect(listener, secret: @secret)
    assert up(peer) == :up
    assert {:ok, {:you, "runner", :paid}} = Hermetic.call(peer, :me)
    assert %{link: :ssl} = Hermetic.info(peer)
  end

  test "what goes over the wire is TLS 1.3, not the frames" do
    {:ok, listener} = listen(secret: @secret)

    {:ok, plain} =
      :gen_tcp.connect(~c"127.0.0.1", Hermetic.port(listener), [:binary, active: false])

    # A plain Hermetic hello is no TLS record: the listener answers with an alert, or closes.
    :ok = :gen_tcp.send(plain, <<0, 0, 0, 5, "hello">>)

    case :gen_tcp.recv(plain, 0, 2_000) do
      {:ok, <<21, _::binary>>} -> :ok
      {:error, :closed} -> :ok
      other -> flunk("expected a TLS alert or a close, got #{inspect(other)}")
    end
  end

  test "the wrong secret gets nowhere" do
    {:ok, listener} = listen(secret: @secret)
    {:ok, peer} = connect(listener, secret: String.duplicate("x", 32))
    refute up(peer) == :up
    refute Hermetic.info(peer).status == :up
  end

  test "each listener makes its own certificate, and the client is shown it" do
    test = self()
    {:ok, one} = listen(secret: @secret)
    {:ok, two} = listen(secret: @secret)

    for listener <- [one, two] do
      {:ok, peer} =
        connect(listener,
          secret: @secret,
          authenticate: fn _hello, identity ->
            send(test, {:saw, identity.certificate})
            :ok
          end
        )

      assert up(peer) == :up
    end

    assert_received {:saw, first}
    assert_received {:saw, second}
    assert is_binary(first) and is_binary(second) and first != second
  end

  test "with neither a secret nor a certificate to check, a client is refused at start" do
    Process.flag(:trap_exit, true)

    assert {:error, {%ArgumentError{message: message}, _}} =
             Hermetic.connect(
               contract: Greeting,
               transport: :ssl,
               host: "127.0.0.1",
               port: 1,
               hello: %{id: "runner"}
             )

    assert message =~ "secret:"
  end

  test "with neither, a listener is refused at start" do
    Process.flag(:trap_exit, true)
    assert {:error, {%ArgumentError{message: message}, _}} = listen([])
    assert message =~ "secret:"
  end
end
