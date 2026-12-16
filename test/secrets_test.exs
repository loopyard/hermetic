defmodule Hermetic.SecretsTest do
  @moduledoc """
  A `secret:` or an `identity:` may be given as a value, a function of no
  arguments, or `{module, function, arguments}`, as `:ssl` takes a
  password. The function is called in `init/1` of the process that needs
  what it gives, so what a supervisor holds (its child specs, its state)
  and what it prints (a status, a crash report) is the function, never
  the secret.

  Nothing here uses `:global`, which belongs to distributed Erlang: the
  one lock Hermetic needs (`:local` listeners, by path) is a process of
  its own.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Hermetic.Authority
  alias Hermetic.Test.{Greeter, Listening}

  @secret "secrets-test-0123456789-abcdefghijklmnopqrstuvwxyz"

  def secret, do: @secret
  def secret(prefix), do: prefix <> binary_part(@secret, 8, byte_size(@secret) - 8)

  defp eventually(fun, tries \\ 300) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  # The caller's options first, so they win (Keyword.get takes the first).
  defp listener(opts) do
    opts ++
      [
        protocol: "greeting",
        handler: Greeter,
        transport: :tcp,
        port: 0,
        hello: %{site: "here"},
        authenticate: fn hello -> {:ok, hello.id, %{tier: :paid}} end
      ]
  end

  defp client(port, opts),
    do:
      opts ++
        [
          protocol: "greeting",
          transport: :tcp,
          host: "127.0.0.1",
          port: port,
          hello: %{id: "shop"}
        ]

  # Whether `term` holds `bytes` anywhere a printer would reach: in a
  # tuple, a list, a map or a binary. A function is opaque to a printer,
  # and to this.
  defp holds?(term, bytes) when is_binary(term), do: :binary.match(term, bytes) != :nomatch
  defp holds?(term, bytes) when is_tuple(term), do: holds?(Tuple.to_list(term), bytes)
  defp holds?([head | tail], bytes), do: holds?(head, bytes) or holds?(tail, bytes)
  defp holds?(term, bytes) when is_map(term), do: holds?(Map.to_list(term), bytes)
  defp holds?(_term, _bytes), do: false

  # As Erlang prints it (`~p`: an Erlang shell, observer, a SASL report)
  # and as Elixir does.
  defp shows?(term, bytes) do
    holds?(term, bytes) or
      IO.chardata_to_string(:io_lib.format(~c"~p", [term])) =~ bytes or
      inspect(term, limit: :infinity, printable_limit: :infinity) =~ bytes
  end

  # Both ends under one supervisor, as an application starts them; the
  # client's spec is added once the listener's port is known.
  defp both(listener_opts, client_opts) do
    # Under the test's own supervisor, which stops it before the next
    # test, whether or not the test stopped it first.
    sup =
      start_supervised!(%{
        id: make_ref(),
        start:
          {Supervisor, :start_link,
           [[{Hermetic.Listener, listener(listener_opts)}], [strategy: :one_for_one]]},
        type: :supervisor,
        restart: :temporary
      })

    [{_, listener, _, _}] = Supervisor.which_children(sup)

    {:ok, client} =
      Supervisor.start_child(
        sup,
        {Hermetic.Peer, client(Hermetic.address(listener), client_opts)}
      )

    assert eventually(fn -> Hermetic.Test.Peers.info(client).status == :up end)
    [{_, server}] = Listening.peers(listener)
    %{sup: sup, listener: listener, client: client, server: server}
  end

  # Everything that holds the options, and can be asked to show them.
  defp printable(%{sup: sup, listener: listener, client: client, server: server}) do
    [
      {"the supervisor's children", Supervisor.which_children(sup)},
      {"the listener's child spec", :supervisor.get_childspec(sup, Hermetic.Listener)},
      {"the client's child spec", :supervisor.get_childspec(sup, Hermetic.Peer)},
      {"the supervisor's status", :sys.get_status(sup)},
      {"the listener's children", Supervisor.which_children(listener)},
      {"the listener's status", :sys.get_status(listener)},
      {"the registrar's status", :sys.get_status(Listening.registrar(listener))},
      {"the peers' supervisor's status", :sys.get_status(Listening.peer_sup(listener))},
      {"the peers' supervisor's children",
       Supervisor.which_children(Listening.peer_sup(listener))},
      {"the server peer's status", :sys.get_status(server)},
      {"the client's status", :sys.get_status(client)}
    ]
  end

  describe "a secret given as a function or {module, function, arguments}" do
    for {form, name} <- [
          {quote(do: fn -> @secret end), "a function"},
          {quote(do: {__MODULE__, :secret, []}), "{m, f, a}"},
          {quote(do: {__MODULE__, :secret, ["secrets-"]}), "{m, f, a} with arguments"}
        ] do
      test "#{name}: both ends prove it, and nothing that holds the options shows it" do
        secret = unquote(form)
        ends = both([secret: secret], secret: secret)

        assert {:ok, {:you, "shop", :paid}} = Hermetic.call(ends.client, :me)

        for {what, term} <- printable(ends),
            do: refute(shows?(term, @secret), "#{what} shows the secret")
      end
    end

    test "a function may give a list, the current secret first" do
      # The listener proves with its current secret; a client that holds
      # the old one first finds it second in its list.
      old = String.duplicate("o", 40)
      ends = both([secret: fn -> [@secret, old] end], secret: fn -> [old, @secret] end)
      assert {:ok, {:you, "shop", :paid}} = Hermetic.call(ends.client, :me)
    end

    test "the two ends given different secrets do not come up" do
      {:ok, listener} = Hermetic.listen(listener(secret: fn -> @secret end))

      {:ok, client} =
        Hermetic.connect(
          client(Hermetic.address(listener),
            secret: fn -> String.duplicate("x", 40) end,
            backoff_ms: {20, 20}
          )
        )

      client_ref = Hermetic.watch(client)
      assert_receive {:hermetic, ^client_ref, :down}
      refute_receive {:hermetic, ^client_ref, :up}, 200
      Hermetic.stop(client)
      Hermetic.stop(listener)
    end

    test "is not in the crash report of a client, a server peer or a listener that crashes" do
      Process.flag(:trap_exit, true)

      log =
        capture_log(fn ->
          ends = both([secret: fn -> @secret end], secret: {__MODULE__, :secret, []})
          refs = for pid <- [ends.server, ends.client], do: {pid, Process.monitor(pid)}

          for {pid, ref} <- refs do
            :ok = GenServer.stop(pid, :boom)
            assert_receive {:DOWN, ^ref, _, _, _}, 2_000
          end

          # The registrar traps exits, so it is stopped as the others are.
          registrar = Listening.registrar(ends.listener)
          ref = Process.monitor(registrar)
          :ok = GenServer.stop(registrar, :boom_too)
          assert_receive {:DOWN, ^ref, _, _, _}, 2_000
          Supervisor.stop(ends.sup)
        end)

      assert log =~ "boom"
      refute log =~ @secret
    end

    test "that gives no secret worth the name fails the start, and says so without it" do
      Process.flag(:trap_exit, true)
      short = "too-short-to-be-a-secret"

      log =
        capture_log(fn ->
          assert {:error, {%ArgumentError{message: message}, _}} =
                   Hermetic.listen(listener(secret: fn -> short end))

          assert message =~ "secret"
          refute message =~ short

          assert {:error, {%ArgumentError{message: message}, _}} =
                   Hermetic.connect(client(1, secret: {String, :duplicate, ["s", 8]}))

          assert message =~ "secret"
        end)

      refute log =~ short
    end
  end

  describe "an identity given as a function" do
    test "both ends show their certificates, and no status shows a key" do
      authority = Authority.new("secrets test")
      hq = Authority.issue(authority, "hq", :server)
      shop = Authority.issue(authority, "shop", :client)
      Agent.start_link(fn -> %{hq: hq, shop: shop} end, name: __MODULE__.Keys)

      ends =
        both(
          [transport: :tls, identity: fn -> Agent.get(__MODULE__.Keys, & &1.hq) end],
          transport: :tls,
          host: "localhost",
          identity: {Agent, :get, [__MODULE__.Keys, &__MODULE__.shop/1]},
          server: "hq"
        )

      assert {:ok, {:you, "shop", :paid}} = Hermetic.call(ends.client, :me)

      for {what, term} <- printable(ends),
          key <- [hq.key, shop.key],
          do: refute(holds?(term, key), "#{what} holds a private key")
    end
  end

  def shop(keys), do: keys.shop

  describe ":global, which is distributed Erlang's" do
    test "is called by no module of Hermetic's" do
      {:ok, modules} = :application.get_key(:hermetic, :modules)
      lib = Path.expand("../lib", __DIR__) <> "/"

      calls =
        for module <- modules,
            String.starts_with?(List.to_string(module.module_info(:compile)[:source]), lib),
            {^module, beam, _file} = :code.get_object_code(module),
            {:ok, {^module, [imports: imports]}} = :beam_lib.chunks(beam, [:imports]),
            {m, f, a} <- imports,
            m in [:global, :global_group, :net_kernel, :erpc, :rpc],
            do: {module, {m, f, a}}

      assert calls == []
    end

    test "holds nothing after listeners and clients on every link have run" do
      dir = Path.join(System.tmp_dir!(), "hermetic-secrets-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      on_exit(fn -> File.rm_rf(dir) end)

      for where <- [
            [transport: :local, path: Path.join(dir, "s.sock")],
            [transport: :memory, address: {__MODULE__, make_ref()}],
            [transport: :tcp, port: 0]
          ] do
        {:ok, listener} = Hermetic.listen(listener([secret: fn -> @secret end] ++ where))

        where =
          if where[:transport] == :tcp,
            do: [transport: :tcp, host: "127.0.0.1", port: Hermetic.address(listener)],
            else: where

        {:ok, client} =
          Hermetic.connect(
            [protocol: "greeting", hello: %{id: "shop"}, secret: {__MODULE__, :secret, []}] ++
              where
          )

        assert eventually(fn -> Hermetic.Test.Peers.info(client).status == :up end)
        Hermetic.stop(client)
        Hermetic.stop(listener)
      end

      assert :global.registered_names() == []
      assert Node.list() == []
      refute Node.alive?()
    end
  end

  describe "the lock a :local listener takes" do
    alias Hermetic.Transport.Lock

    test "is held by one at a time, and let go by a holder that dies" do
      me = self()
      key = {__MODULE__, make_ref()}

      holder =
        spawn(fn ->
          Lock.hold(key, fn ->
            send(me, :held)
            Process.sleep(:infinity)
          end)
        end)

      assert_receive :held

      waiters =
        for n <- 1..3 do
          spawn(fn ->
            Lock.hold(key, fn ->
              send(me, {:got, n, self()})

              receive do
                :go -> :ok
              end
            end)

            send(me, {:done, n})
          end)
          |> tap(fn _ -> queued(key, n) end)
        end

      refute_receive {:got, _, _}, 50
      # A waiter that dies waiting is passed over.
      Process.exit(Enum.at(waiters, 0), :kill)
      Process.exit(holder, :kill)

      assert_receive {:got, 2, pid}
      refute_receive {:got, 3, _}, 50
      send(pid, :go)
      assert_receive {:done, 2}
      assert_receive {:got, 3, pid}
      send(pid, :go)
      assert_receive {:done, 3}

      # Free again: nothing is left of the key.
      assert Lock.hold(key, fn -> :mine end) == :mine
      refute Map.has_key?(:sys.get_state(Lock), key)
    end

    test "gives what the function gives, and lets go when it raises" do
      key = {__MODULE__, make_ref()}
      assert_raise RuntimeError, fn -> Lock.hold(key, fn -> raise "no" end) end
      assert Lock.hold(key, fn -> {:ok, 1} end) == {:ok, 1}
    end

    # Waits until `n` processes wait on `key`, so the waiters are queued
    # in the order they were spawned, however loaded the machine.
    defp queued(key, n) do
      waiting =
        case :sys.get_state(Hermetic.Transport.Lock) do
          %{^key => {_holder, waiting}} -> :queue.len(waiting)
          _ -> 0
        end

      if waiting < n do
        Process.sleep(1)
        queued(key, n)
      end
    end
  end
end
