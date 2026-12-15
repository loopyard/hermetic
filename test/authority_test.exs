defmodule Hermetic.AuthorityTest do
  use ExUnit.Case, async: true

  alias Hermetic.Authority

  defp valid?(root, certificate),
    do: :public_key.pkix_path_validation(root, [certificate], []) |> elem(0) == :ok

  test "what an authority issues chains to it, names its machine, and says its role" do
    authority = Authority.new("coffee")
    shop = Authority.issue(authority, "main-street")
    hq = Authority.issue(authority, "hq", :server)

    assert valid?(authority.certificate, shop.certificate)
    assert shop.authority == authority.certificate
    assert Authority.name(shop.certificate) == "main-street"
    assert Authority.name(authority.certificate) == "coffee"
    assert Authority.for?(shop.certificate, :client)
    refute Authority.for?(shop.certificate, :server)
    assert Authority.for?(hq.certificate, :server)
    refute Authority.for?(hq.certificate, :client)
    refute Authority.for?(authority.certificate, :server)
  end

  test "another authority of the same name signs nothing this one accepts" do
    ours = Authority.new("coffee")
    theirs = Authority.new("coffee")
    refute valid?(ours.certificate, Authority.issue(theirs, "main-street").certificate)
  end

  test "an issued certificate cannot sign another" do
    authority = Authority.new("coffee")
    shop = Authority.issue(authority, "main-street")
    forged = Authority.issue(%{certificate: shop.certificate, key: shop.key}, "hq", :server)

    assert {:error, _} =
             :public_key.pkix_path_validation(
               authority.certificate,
               [shop.certificate, forged.certificate],
               []
             )
  end

  test "every machine gets a key of its own" do
    authority = Authority.new("coffee")
    a = Authority.issue(authority, "a")
    b = Authority.issue(authority, "a")
    assert a.key != b.key and a.key != authority.key and a.certificate != b.certificate
  end

  test "does not expire unless asked, and then does" do
    authority = Authority.new("coffee")
    assert valid?(authority.certificate, Authority.issue(authority, "a").certificate)

    assert valid?(
             authority.certificate,
             Authority.issue(authority, "a", :client, days: 1).certificate
           )

    assert_raise FunctionClauseError, fn -> Authority.issue(authority, "a", :client, days: 0) end
  end

  test "a machine's key never has to travel: it sends the public half, and is sent a certificate" do
    authority = Authority.new("coffee")
    %{key: key, public: public} = Authority.key()
    certificate = Authority.certify(authority, "main-street", public)
    identity = Authority.identity(certificate, key, authority.certificate)

    assert valid?(authority.certificate, certificate)
    assert Authority.name(certificate) == "main-street"
    assert Authority.for?(certificate, :client)
    assert {:ok, ^identity} = identity |> Authority.to_pem() |> Authority.from_pem()
    assert_raise FunctionClauseError, fn -> Authority.certify(authority, "x", "not a key") end
    assert_raise ArgumentError, fn -> Authority.certify(authority, "x", <<4, 1::512>>) end
  end

  test "trusting a second root, to text and back" do
    old = Authority.new("coffee")
    new = Authority.new("coffee")
    shop = old |> Authority.issue("main-street") |> Authority.trust(new.certificate)
    assert shop.authority == [old.certificate, new.certificate]
    assert Authority.trust(shop, new.certificate) == shop
    assert {:ok, ^shop} = shop |> Authority.to_pem() |> Authority.from_pem()
  end

  test "to text and back" do
    authority = Authority.new("coffee")
    shop = Authority.issue(authority, "main-street")
    assert {:ok, ^authority} = authority |> Authority.to_pem() |> Authority.from_pem()
    assert {:ok, ^shop} = shop |> Authority.to_pem() |> Authority.from_pem()
    assert {:error, :not_ours} = Authority.from_pem("hello")
  end
end

defmodule Hermetic.IdentityTest do
  @moduledoc "A certificate for each machine, over a real connection."
  use ExUnit.Case, async: true

  alias Hermetic.Authority
  alias Hermetic.Test.{Greeting, GreetingRouter}

  setup do
    authority = Authority.new("coffee")

    %{
      authority: authority,
      hq: Authority.issue(authority, "hq", :server),
      shop: Authority.issue(authority, "main-street")
    }
  end

  defp listen(opts) do
    Hermetic.listen(
      opts ++
        [
          contract: Greeting,
          router: GreetingRouter,
          transport: :tls,
          ip: "127.0.0.1",
          port: 0,
          hello: %{site: "here"},
          authenticate: fn _hello, identity -> {:ok, identity.name, %{tier: :paid}} end
        ]
    )
  end

  defp connect(listener, opts) do
    {:ok, peer} =
      Hermetic.connect(
        opts ++
          [
            contract: Greeting,
            transport: :tls,
            host: "127.0.0.1",
            port: Hermetic.address(listener),
            hello: %{id: "whatever I say"}
          ]
      )

    peer_ref = Hermetic.watch(peer)

    receive do
      {:hermetic, ^peer_ref, :up} -> {:up, peer}
    after
      1_500 -> {:not_up, peer}
    end
  end

  test "no secret: each end is who its certificate says, not who it says", context do
    test = self()
    {:ok, listener} = listen(identity: context.hq)

    {:up, peer} =
      connect(listener,
        identity: context.shop,
        authenticate: fn _hello, identity ->
          send(test, {:server_is, identity.name})
          :ok
        end
      )

    assert_received {:server_is, "hq"}
    assert {:ok, {:you, "main-street", :paid}} = Hermetic.call(peer, :me)
    assert is_pid(Hermetic.Test.Listening.whereis(listener, "main-street"))
  end

  test "a machine with no certificate, or one from another root, gets nowhere", context do
    {:ok, listener} = listen(identity: context.hq)
    stranger = Authority.issue(Authority.new("coffee"), "main-street")

    assert {:not_up, _} = connect(listener, identity: stranger)
    assert {:not_up, _} = connect(listener, secret: String.duplicate("s", 32))
    assert Hermetic.Listener.peers(listener) == []
  end

  test "a client's certificate is refused as a server's", context do
    # A shop answering as headquarters, with the certificate it was given:
    # said through socket:, since identity: would refuse it at start.
    impostor = Authority.issue(context.authority, "hq")

    {:ok, listener} =
      listen(
        secret: String.duplicate("s", 32),
        socket: [certs_keys: [%{cert: impostor.certificate, key: {:ECPrivateKey, impostor.key}}]]
      )

    assert {:not_up, _} =
             connect(listener, identity: context.shop, secret: String.duplicate("s", 32))
  end

  test "a root is changed with nothing stopping: both trusted, then machines move one at a time",
       context do
    new = Authority.new("coffee")
    old_root = context.authority.certificate
    # 1. Everyone trusts both roots; certificates are still the old root's.
    {:ok, listener} = listen(identity: Authority.trust(context.hq, new.certificate))
    assert {:up, _} = connect(listener, identity: Authority.trust(context.shop, new.certificate))

    # 2. A machine moves to the new root, and still reaches a server on the old.
    moved = new |> Authority.issue("airport") |> Authority.trust(old_root)
    assert {:up, airport} = connect(listener, identity: moved)
    assert {:ok, {:you, "airport", :paid}} = Hermetic.call(airport, :me)

    # 3. The server moves; machines on either root reach it.
    new_hq = new |> Authority.issue("hq", :server) |> Authority.trust(old_root)
    {:ok, listener} = listen(identity: new_hq)
    assert {:up, _} = connect(listener, identity: moved)
    assert {:up, _} = connect(listener, identity: Authority.trust(context.shop, new.certificate))

    # 4. The old root is dropped: what it issued is no longer taken.
    {:ok, listener} = listen(identity: Authority.issue(new, "hq", :server))
    assert {:up, _} = connect(listener, identity: Authority.issue(new, "airport"))

    assert {:not_up, _} =
             connect(listener, identity: Authority.trust(context.shop, new.certificate))
  end

  test "an identity issued for the other role, or mixed with socket: certificates, is refused at start",
       context do
    Process.flag(:trap_exit, true)

    assert %ArgumentError{message: "identity: was not issued for a server" <> _} =
             assert_raise(ArgumentError, fn -> listen(identity: context.shop) end)

    assert %ArgumentError{message: "identity: sets the certificates" <> _} =
             assert_raise(ArgumentError, fn ->
               listen(identity: context.hq, socket: [cacertfile: "ca.pem"])
             end)

    assert %ArgumentError{message: "identity: takes what" <> _} =
             assert_raise(ArgumentError, fn -> listen(identity: :hq) end)
  end

  test "one certificate of a machine's can be told from another, and refused alone", context do
    renewed = Authority.issue(context.authority, "main-street")
    leaked = Authority.fingerprint(context.shop.certificate)
    assert leaked != Authority.fingerprint(renewed.certificate)

    {:ok, listener} =
      listen(
        identity: context.hq,
        authenticate: fn _hello, %{name: "main-street", fingerprint: print} ->
          if print == leaked, do: {:error, :revoked}, else: {:ok, "main-street"}
        end
      )

    assert {:not_up, _} = connect(listener, identity: context.shop)
    assert {:up, _} = connect(listener, identity: renewed)
  end

  test "an identity over a link that shows no certificates is refused at start", context do
    Process.flag(:trap_exit, true)

    assert %ArgumentError{message: "identity: needs transport: :tls" <> _} =
             assert_raise(ArgumentError, fn ->
               listen(identity: context.hq, transport: :tcp, anyone: true)
             end)

    assert %ArgumentError{message: "identity: sets the certificates" <> _} =
             assert_raise(ArgumentError, fn ->
               listen(identity: context.hq, socket: [partial_chain: fn _ -> :unknown_ca end])
             end)
  end

  test "a machine's private key is not shown in its connection's state", context do
    {:ok, listener} = listen(identity: context.hq)
    {:up, peer} = connect(listener, identity: context.shop)
    refute :erlang.term_to_binary(:sys.get_status(peer)) =~ context.shop.key
    server = Hermetic.Test.Listening.whereis(listener, "main-street")
    refute :erlang.term_to_binary(:sys.get_status(server)) =~ context.hq.key
  end

  test "without an identity of our own, a certificate's name is not offered", context do
    test = self()

    {:ok, listener} =
      listen(secret: String.duplicate("s", 32), authenticate: fn hello -> {:ok, hello.id} end)

    {:up, _peer} =
      connect(listener,
        secret: String.duplicate("s", 32),
        authenticate: fn _hello, identity ->
          send(test, {:saw, identity})
          :ok
        end
      )

    assert_received {:saw, %{name: nil, fingerprint: nil, certificate: certificate}}
                    when is_binary(certificate)

    _ = context
  end
end
