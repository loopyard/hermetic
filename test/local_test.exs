defmodule Hermetic.LocalTest do
  @moduledoc """
  Which link for which distance. Two programs on one machine talk over a
  Unix socket in a folder only its owner can open, unencrypted, because
  the operating system keeps it private. Anything that crosses a network
  is encrypted, LAN included: plain TCP is for loopback, or a network that
  says it encrypts already.
  """
  use ExUnit.Case, async: false

  alias Hermetic.Test.{Greeting, GreetingRouter}

  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {20, 100}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)
  @secret :crypto.strong_rand_bytes(32)

  defp private_dir do
    dir = Path.join(System.tmp_dir!(), "hermetic-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp listen(opts) do
    defaults = [
      contract: Greeting,
      router: GreetingRouter,
      transport: :tcp,
      anyone: true,
      hello: %{site: "here"},
      authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end
    ]

    start_supervised({Hermetic.Listener, Keyword.merge(defaults ++ @fast_listener, opts)},
      id: make_ref()
    )
  end

  defp dial(opts) do
    defaults = [contract: Greeting, hello: %{id: "runner"}]
    start_supervised!({Hermetic.Peer, Keyword.merge(defaults ++ @fast, opts)}, id: make_ref())
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  describe "a Unix socket" do
    test "carries calls between two programs on one machine" do
      path = Path.join(private_dir(), "hermetic.sock")
      {:ok, listener} = listen(transport: :local, path: path)
      assert Hermetic.address(listener) == path

      peer = dial(transport: :local, path: path)
      assert eventually(fn -> Hermetic.Test.Peers.info(peer).status == :up end)
      assert {:ok, {:you, "runner", :paid}} = Hermetic.call(peer, :me)
    end

    test "is only its owner's, and goes when its listener does" do
      path = Path.join(private_dir(), "hermetic.sock")
      {:ok, listener} = listen(transport: :local, path: path)
      assert {:ok, %{mode: mode}} = File.stat(path)
      assert Bitwise.band(mode, 0o077) == 0

      GenServer.stop(listener)
      refute File.exists?(path)
    end

    test "isn't opened in a folder anyone else can open" do
      dir = private_dir()
      File.chmod!(dir, 0o755)

      assert {:error, {{:not_private, ^dir, _}, _}} =
               listen(transport: :local, path: Path.join(dir, "hermetic.sock"))
    end

    test "left behind by a listener that is gone is replaced; one in use is not" do
      path = Path.join(private_dir(), "hermetic.sock")
      {:ok, stale} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, path}])
      :gen_tcp.close(stale)
      assert File.exists?(path)

      {:ok, _listener} = listen(transport: :local, path: path)
      assert {:error, {{:in_use, ^path}, _}} = listen(transport: :local, path: path)
    end

    test "still proves a secret when there is one" do
      path = Path.join(private_dir(), "hermetic.sock")
      {:ok, _} = listen(transport: :local, path: path, secret: @secret)
      right = dial(transport: :local, path: path, secret: @secret)
      wrong = dial(transport: :local, path: path, secret: :crypto.strong_rand_bytes(32))
      assert eventually(fn -> Hermetic.Test.Peers.info(right).status == :up end)
      refute Hermetic.Test.Peers.info(wrong).status == :up
    end
  end

  describe "plain TCP" do
    defp client(opts) do
      Hermetic.Peer.init(
        Keyword.merge(
          [contract: Greeting, transport: :tcp, anyone: true, hello: %{id: "x"}, port: 1],
          opts
        )
      )
    end

    test "is refused to anywhere but loopback, LAN included" do
      for host <- ["10.0.1.77", "192.168.1.5", "server.lan", "example.com"] do
        assert_raise ArgumentError, ~r/unencrypted/, fn -> client(host: host) end
      end
    end

    test "is fine on loopback" do
      for host <- ["127.0.0.1", "localhost", "::1", {127, 0, 0, 1}] do
        assert {:ok, _, _} = client(host: host)
      end
    end

    test "is allowed off loopback only when the network says it encrypts" do
      assert {:ok, _, _} = client(host: "loopyard.internal", network_encrypts: true)
    end

    test "listens on loopback unless told otherwise, and not openly without the claim" do
      {:ok, listener} = listen(port: 0)

      assert {:ok, {{127, 0, 0, 1}, _}} =
               :inet.sockname(Hermetic.Test.Listening.state(listener).listen.socket)

      assert %ArgumentError{message: message} =
               assert_raise(ArgumentError, fn -> listen(port: 0, ip: "0.0.0.0") end)

      assert message =~ "unencrypted"

      assert {:ok, _} = listen(port: 0, ip: "0.0.0.0", network_encrypts: true)
    end
  end

  describe "TLS" do
    test "may go anywhere" do
      assert {:ok, _, _} =
               client(host: "10.0.1.77", transport: :tls, secret: String.duplicate("s", 32))
    end
  end
end
