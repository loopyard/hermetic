defmodule Hermetic.TransportBehaviourTest do
  @moduledoc """
  A link is a module. One of your own, passed as `transport:`, carries
  two peers as the built-in ones do; it alone says what keeps it
  private.
  """
  use ExUnit.Case, async: false

  alias Hermetic.Test.{Greeting, GreetingRouter}
  alias Hermetic.Transport

  @fast [heartbeat: 100, dead_after: 2_000, backoff: {20, 100}]

  defmodule Marked do
    @moduledoc """
    TCP on loopback, with every frame marked: a frame that isn't is
    refused. Only the callbacks a link must have: no handshake, binding
    or unlisten of its own. Private only when asked to be
    (`marked: true`), so its own rule is the one that holds.
    """
    @behaviour Hermetic.Transport

    alias Hermetic.Transport.TCP

    @impl true
    defdelegate connect(host, port, opts, timeout), to: TCP
    @impl true
    defdelegate listen(port, opts), to: TCP
    @impl true
    defdelegate accept(listen, timeout), to: TCP
    @impl true
    defdelegate close(socket), to: TCP
    @impl true
    defdelegate next(socket), to: TCP
    @impl true
    defdelegate give(socket, pid), to: TCP
    @impl true
    defdelegate cap(socket, size), to: TCP
    @impl true
    defdelegate port(listen), to: TCP

    @impl true
    def send(socket, data), do: TCP.send(socket, ["M", data])

    @impl true
    def recv(socket, timeout) do
      case TCP.recv(socket, timeout) do
        {:ok, "M" <> data} -> {:ok, data}
        {:ok, _} -> {:error, :unmarked}
        error -> error
      end
    end

    @impl true
    def classify(socket, message) do
      case TCP.classify(socket, message) do
        {:data, "M" <> data} -> {:data, data}
        {:data, _} -> {:error, :unmarked}
        other -> other
      end
    end

    @impl true
    def private!(_where, opts, _role) do
      if Keyword.get(opts, :marked) != true, do: raise(ArgumentError, "not marked")
      :ok
    end
  end

  defmodule NotALink do
    @moduledoc false
    def connect(_, _, _, _), do: {:error, :nope}
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  describe "a link of your own" do
    test "carries two peers, every frame through it" do
      listener =
        start_supervised!(
          {Hermetic.Listener,
           [
             transport: Marked,
             marked: true,
             port: 0,
             contract: Greeting,
             router: GreetingRouter,
             hello: %{site: "here"},
             authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end
           ] ++ @fast}
        )

      port = Hermetic.port(listener)

      peer =
        start_supervised!(
          {Hermetic.Peer,
           [
             transport: Marked,
             marked: true,
             host: "localhost",
             port: port,
             contract: Greeting,
             hello: %{id: "custom"}
           ] ++ @fast}
        )

      assert eventually(fn -> Hermetic.info(peer).status == :up end)
      assert {:ok, {:you, "custom", :paid}} = Hermetic.call(peer, :me)
      assert Hermetic.info(peer).link == Marked

      # A plain TCP client speaks unmarked frames: the listener's link
      # refuses its hello, and says so in a marked frame.
      {:ok, plain} = Transport.connect(:tcp, "localhost", port, [], 1_000)
      :ok = Transport.send(plain, "hello")
      assert {:ok, "M" <> refused} = Transport.recv(plain, 2_000)
      assert :erlang.binary_to_term(refused, [:safe]) == {:refused, :unmarked}
    end

    test "is wrapped, with the defaults for what it leaves out" do
      {:ok, l} = Transport.listen(Marked, 0, [])
      assert %Transport{mod: Marked, kind: Marked} = l
      {:ok, port} = Transport.port(l)

      me = self()

      task =
        Task.async(fn ->
          with {:ok, c} <- Transport.connect(Marked, "localhost", port, [], 1_000),
               :ok <- Transport.give(c, me),
               do: {:ok, c}
        end)

      {:ok, s} = Transport.accept(l, 1_000)
      {:ok, c} = Task.await(task)

      assert {:ok, ^s} = Transport.handshake(s, 1_000)
      assert Transport.binding(s) == <<>>

      :ok = Transport.send(c, "one")
      assert {:ok, "one"} = Transport.recv(s, 1_000)

      Transport.close(c)
      assert :ok = Transport.unlisten(l)
      refute Transport.open?(l)
    end

    test "says itself what keeps it private" do
      assert :ok = Transport.private!(Marked, "example.com", [marked: true], :client)

      assert_raise ArgumentError, "not marked", fn ->
        Transport.private!(Marked, "127.0.0.1", [], :server)
      end
    end

    test "a module that isn't one, or an unknown name, is refused as before" do
      for kind <- [NotALink, :udp, Hermetic.NoSuchModule, "tcp"] do
        assert_raise ArgumentError,
                     "transport must be :memory, :local, :ssl or :tcp, got #{inspect(kind)}",
                     fn -> Transport.private!(kind, nil, [], :client) end
      end
    end
  end
end
