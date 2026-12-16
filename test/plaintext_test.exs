defmodule Hermetic.PlaintextTest.Handler do
  @moduledoc false
  @behaviour Hermetic.Handler

  @impl true
  def handle_call(:ping, _peer), do: :pong
end

defmodule Hermetic.PlaintextTest do
  @moduledoc """
  Where unencrypted TCP may go. Plain TCP is for loopback: a client
  refuses to dial anywhere else, LAN included, and a listener binds to
  loopback and refuses any wider address, however it is asked (`ip:`,
  `socket: [ip: ...]`, `socket: [fd: ...]`), unless it is told the network
  encrypts already. Plain TCP with no secret starts only with
  `anyone: true`. TLS and peers in one BEAM are not held to the rule.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Hermetic.Test.Helpers

  alias Hermetic.PlaintextTest.Handler
  alias Hermetic.Test.Listening
  alias Hermetic.Transport

  @fast [heartbeat_ms: 100, dead_after_ms: 2_000, backoff_ms: {20, 100}]
  @fast_listener Keyword.delete(@fast, :backoff_ms)

  defp listen(opts) do
    defaults = [protocol: "plain", handler: Handler, transport: :tcp, anyone: true, port: 0]

    start_supervised({Hermetic.Listener, Keyword.merge(defaults ++ @fast_listener, opts)},
      id: make_ref()
    )
  end

  defp dial(port, opts) do
    defaults = [protocol: "plain", transport: :tcp, anyone: true, host: "127.0.0.1", port: port]
    start_supervised!({Hermetic.Peer, Keyword.merge(defaults ++ @fast, opts)}, id: make_ref())
  end

  # A client's options checked and resolved, without dialing anything.
  defp client(opts) do
    Hermetic.Peer.init(
      Keyword.merge(
        [protocol: "plain", transport: :tcp, anyone: true, hello: %{id: "x"}, port: 1],
        opts
      )
    )
  end

  # Refused options raise in the caller; a refusal that needs the started
  # process is its start's error.
  defp start_error(fun) do
    Process.flag(:trap_exit, true)

    case (try do
            fun.()
          rescue
            error in ArgumentError -> {:error, {error, __STACKTRACE__}}
          end) do
      {:error, {%ArgumentError{message: message}, _}} -> {:argument, message}
      {:error, {{%ArgumentError{message: message}, _}, _}} -> {:argument, message}
      {:ok, pid} -> {:started, pid}
      other -> other
    end
  end

  describe "plain TCP with no secret" do
    test "is refused at start, either side, unless anyone: true" do
      assert {:argument, message} =
               start_error(fn ->
                 Hermetic.listen(protocol: "plain", handler: Handler, port: 0, transport: :tcp)
               end)

      assert message =~ "secret:" and message =~ "anyone: true"

      assert {:argument, _} =
               start_error(fn ->
                 Hermetic.connect(protocol: "plain", host: "127.0.0.1", port: 1, transport: :tcp)
               end)

      {:ok, l} = listen(anyone: true)
      c = dial(Hermetic.address(l), anyone: true)
      assert eventually(fn -> up?(c) end)
      assert {:ok, :pong} = Hermetic.call(c, :ping)
    end
  end

  describe "a plain TCP client" do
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

    # An address this machine doesn't have (192.0.2.1, TEST-NET-1): a
    # client bound to it can't connect, so one that comes up ignored ip:.
    test "connect: ip: binds the client's socket" do
      {:ok, listener} = listen([])
      client = dial(Hermetic.address(listener), ip: {192, 0, 2, 1})

      assert never(fn -> up?(client) end, 1_000),
             "connected from an address this machine doesn't have: ip: was ignored"
    end
  end

  describe "a plain TCP listener" do
    test "listens on loopback unless told otherwise, and not openly without the claim" do
      {:ok, listener} = listen(port: 0)

      assert {:ok, {{127, 0, 0, 1}, _}} =
               :inet.sockname(Listening.socket(listener).socket)

      assert %ArgumentError{message: message} =
               assert_raise(ArgumentError, fn -> listen(port: 0, ip: "0.0.0.0") end)

      assert message =~ "unencrypted"

      assert {:ok, _} = listen(port: 0, ip: "0.0.0.0", network_encrypts: true)
    end

    # socket: options come after the loopback bind, and gen_tcp takes the
    # last ip:, so the rule has to see them too.
    test "a plain TCP listener can't be bound off loopback through socket:" do
      {result, _log} =
        with_log(fn ->
          Listening.start(
            protocol: "plain",
            handler: Handler,
            transport: :tcp,
            anyone: true,
            port: 0,
            socket: [ip: {0, 0, 0, 0}]
          )
        end)

      case result do
        {:ok, listener} ->
          {:ok, {ip, _}} = :inet.sockname(Listening.socket(listener).socket)
          GenServer.stop(listener)

          assert Transport.loopback?(ip),
                 "plain TCP listening on #{:inet.ntoa(ip)} with no unencrypted: claim"

        {:error, {%ArgumentError{}, _}} ->
          :ok
      end
    end

    test "fd: of a socket bound to every address can't widen a plain TCP listener" do
      Process.flag(:trap_exit, true)
      {:ok, wide} = :gen_tcp.listen(0, ip: {0, 0, 0, 0})
      {:ok, fd} = :inet.getfd(wide)

      capture_log(fn ->
        send(
          self(),
          {:r,
           Hermetic.listen(
             protocol: "plain",
             handler: Handler,
             transport: :tcp,
             anyone: true,
             port: 0,
             socket: [fd: fd]
           )}
        )
      end)

      assert_received {:r, r}

      case r do
        {:ok, listener} ->
          {:ok, {address, _}} = Listening.socket(listener).socket |> :inet.sockname()

          GenServer.stop(listener)
          assert address == {127, 0, 0, 1}

        {:error, _} ->
          :ok
      end

      :gen_tcp.close(wide)
    end
  end

  describe "TLS" do
    test "may go anywhere" do
      assert {:ok, _, _} =
               client(host: "10.0.1.77", transport: :tls, secret: String.duplicate("s", 32))
    end
  end

  describe "peers in one BEAM" do
    test "are not held to the plaintext rule: nothing leaves the BEAM" do
      assert :ok = Transport.private!(:memory, nil, [], :client)
      assert :ok = Transport.private!(:memory, nil, [], :server)
    end
  end
end
