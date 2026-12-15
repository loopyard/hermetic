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
        transport: :tls,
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
        transport: :tls,
        host: "127.0.0.1",
        port: Hermetic.address(listener),
        hello: %{id: "runner"}
      ] ++ opts
    )
  end

  defp up(peer) do
    peer_ref = Hermetic.watch(peer)

    receive do
      {:hermetic, ^peer_ref, :up} -> :up
      {:hermetic, ^peer_ref, {:down, why}} -> {:down, why}
    after
      1_500 -> :nothing
    end
  end

  test "a secret is all it takes: no certificate on either side" do
    {:ok, listener} = listen(secret: @secret)
    {:ok, peer} = connect(listener, secret: @secret)
    assert up(peer) == :up
    assert {:ok, {:you, "runner", :paid}} = Hermetic.call(peer, :me)
    assert {:ok, %{link: :tls}} = Hermetic.info(peer)
  end

  test "what goes over the wire is TLS 1.3, not the frames" do
    {:ok, listener} = listen(secret: @secret)

    {:ok, plain} =
      :gen_tcp.connect(~c"127.0.0.1", Hermetic.address(listener), [:binary, active: false])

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
    refute Hermetic.Test.Peers.info(peer).status == :up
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

    assert %ArgumentError{message: message} =
             assert_raise(ArgumentError, fn ->
               Hermetic.connect(
                 contract: Greeting,
                 transport: :tls,
                 host: "127.0.0.1",
                 port: 1,
                 hello: %{id: "runner"}
               )
             end)

    assert message =~ "secret:"
  end

  test "with neither, a listener is refused at start" do
    Process.flag(:trap_exit, true)
    assert %ArgumentError{message: message} = assert_raise(ArgumentError, fn -> listen([]) end)
    assert message =~ "secret:"
  end

  describe "with no transport: said" do
    test "it is TLS, and a secret is all it takes" do
      {:ok, listener} =
        Hermetic.listen(
          contract: Greeting,
          router: GreetingRouter,
          ip: "127.0.0.1",
          port: 0,
          secret: @secret,
          hello: %{site: "here"},
          authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end
        )

      {:ok, peer} =
        Hermetic.connect(
          contract: Greeting,
          host: "127.0.0.1",
          port: Hermetic.address(listener),
          secret: @secret,
          hello: %{id: "runner"}
        )

      assert up(peer) == :up
      assert Hermetic.Test.Peers.info(peer).link == :tls
      assert {:ok, {:you, "runner", :paid}} = Hermetic.call(peer, :me)
    end

    test "with no secret either, starting is refused, naming secret:" do
      Process.flag(:trap_exit, true)

      assert %ArgumentError{message: message} =
               assert_raise(ArgumentError, fn ->
                 Hermetic.listen(contract: Greeting, router: GreetingRouter, port: 0)
               end)

      assert message =~ "secret:"

      assert %ArgumentError{message: message} =
               assert_raise(ArgumentError, fn ->
                 Hermetic.connect(
                   contract: Greeting,
                   host: "127.0.0.1",
                   port: 1,
                   hello: %{id: "runner"}
                 )
               end)

      assert message =~ "secret:"
    end
  end

  describe "changing a secret with nothing stopping" do
    @old String.duplicate("o", 32)
    @new String.duplicate("n", 32)

    test "clients are given both, the server changes, then the old one goes" do
      # 1. Clients hold both; the server still has the old one.
      {:ok, listener} = listen(secret: @old)
      {:ok, peer} = connect(listener, secret: [@new, @old])
      assert up(peer) == :up

      # 2. The server changes. Clients with both still reach it; one with
      #    only the old does not.
      {:ok, listener} = listen(secret: @new)
      {:ok, both} = connect(listener, secret: [@new, @old])
      assert up(both) == :up
      assert {:ok, {:you, "runner", :paid}} = Hermetic.call(both, :me)
      {:ok, behind} = connect(listener, secret: @old)
      refute up(behind) == :up

      # 3. The old one is dropped.
      {:ok, only_new} = connect(listener, secret: @new)
      assert up(only_new) == :up
    end

    test "a server with a list proves with the first, and a short secret in a list is refused" do
      Process.flag(:trap_exit, true)
      {:ok, listener} = listen(secret: [@new, @old])
      {:ok, peer} = connect(listener, secret: @new)
      assert up(peer) == :up
      {:ok, old} = connect(listener, secret: @old)
      refute up(old) == :up

      assert %ArgumentError{} =
               assert_raise(ArgumentError, fn -> listen(secret: [@new, "short"]) end)
    end

    # Found in review: a nil first in a list made a server prove nothing
    # and take anyone, and got past "needs a way to know the other end".
    test "a list with a nil in it, or with nothing in it, is refused at start" do
      Process.flag(:trap_exit, true)

      for bad <- [[nil], [nil, @new], [@new, nil], []] do
        assert %ArgumentError{} = assert_raise(ArgumentError, fn -> listen(secret: bad) end)

        assert %ArgumentError{} =
                 assert_raise(ArgumentError, fn ->
                   Hermetic.connect(
                     contract: Greeting,
                     host: "127.0.0.1",
                     port: 1,
                     hello: %{id: "runner"},
                     secret: bad
                   )
                 end)
      end
    end

    test "the secret a connection was proven with is not shown in its state" do
      {:ok, listener} = listen(secret: @old)
      {:ok, peer} = connect(listener, secret: [@new, @old])
      assert up(peer) == :up
      refute inspect(:sys.get_status(peer), limit: :infinity) =~ @old
      refute inspect(:sys.get_status(peer), limit: :infinity) =~ @new
    end
  end
end
