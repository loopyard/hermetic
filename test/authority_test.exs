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

  test "a server's certificate lasts 30 days; a client's and a root's don't expire unless asked" do
    authority = Authority.new("coffee")
    assert Authority.expires(authority.certificate) == :never
    assert Authority.expires(Authority.issue(authority, "a").certificate) == :never

    hq = Authority.issue(authority, "hq", :server)
    assert valid?(authority.certificate, hq.certificate)
    days = DateTime.diff(Authority.expires(hq.certificate), DateTime.utc_now(), :day)
    assert days in 29..30

    %{public: public} = Authority.key()
    renewed = Authority.certify(authority, "hq", public, :server)
    assert DateTime.diff(Authority.expires(renewed), DateTime.utc_now(), :day) in 29..30

    short = Authority.issue(authority, "a", :client, days: 1).certificate
    assert valid?(authority.certificate, short)
    assert DateTime.diff(Authority.expires(short), DateTime.utc_now(), :hour) in 23..24

    forever = Authority.issue(authority, "hq", :server, days: :never).certificate
    assert Authority.expires(forever) == :never

    for days <- [0, -1, nil, :forever] do
      assert_raise ArgumentError, ~r/days: must be a positive integer or :never/, fn ->
        Authority.issue(authority, "a", :client, days: days)
      end
    end
  end

  test "an issued certificate names its key, and the root's (subject and authority key ids)" do
    authority = Authority.new("coffee")
    hq = Authority.issue(authority, "hq", :server)
    ski = {2, 5, 29, 14}
    aki = {2, 5, 29, 35}

    extensions = fn der ->
      {:OTPCertificate, {:OTPTBSCertificate, _, _, _, _, _, _, _, _, _, extensions}, _, _} =
        :public_key.pkix_decode_cert(der, :otp)

      Map.new(extensions, fn {:Extension, id, _critical, value} -> {id, value} end)
    end

    root = extensions.(authority.certificate)
    issued = extensions.(hq.certificate)
    assert byte_size(root[ski]) == 20
    assert byte_size(issued[ski]) == 20
    assert root[ski] != issued[ski]
    assert {:AuthorityKeyIdentifier, root_id, _, _} = issued[aki]
    assert root_id == root[ski]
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
  alias Hermetic.Test.Greeter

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
          protocol: "greeting",
          handler: Greeter,
          transport: :tls,
          ip: "127.0.0.1",
          port: 0,
          hello: %{site: "here"},
          authenticate: fn _hello, identity -> {:ok, identity.name, %{tier: :paid}} end
        ]
    )
  end

  # A client with an identity means the server "hq", unless a test says.
  defp connect(listener, opts) do
    {:ok, peer} =
      Hermetic.connect(
        opts ++
          pin(opts) ++
          [
            protocol: "greeting",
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

  defp pin(opts), do: if(Keyword.has_key?(opts, :identity), do: [server: "hq"], else: [])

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

  test "a client names the server it means; another server of the same root is refused",
       context do
    branch = Authority.issue(context.authority, "branch", :server)
    {:ok, listener} = listen(identity: branch)

    assert {:not_up, peer} = connect(listener, identity: context.shop)
    assert {:ok, %{dial_error: :wrong_server}} = Hermetic.info(peer)

    assert {:up, _} = connect(listener, identity: context.shop, server: "branch")
    assert {:up, _} = connect(listener, identity: context.shop, server: :any)
  end

  test "a client with an identity and no server:, or server: without an identity, is refused at start",
       context do
    Process.flag(:trap_exit, true)
    {:ok, listener} = listen(identity: context.hq)
    port = Hermetic.address(listener)
    base = [protocol: "greeting", host: "127.0.0.1", port: port]

    assert %ArgumentError{message: "identity: needs server:" <> _} =
             assert_raise(ArgumentError, fn ->
               Hermetic.connect([identity: context.shop] ++ base)
             end)

    assert %ArgumentError{message: "server: names the server" <> _} =
             assert_raise(ArgumentError, fn ->
               Hermetic.connect([secret: String.duplicate("s", 32), server: "hq"] ++ base)
             end)

    assert %ArgumentError{message: "server: must be" <> _} =
             assert_raise(ArgumentError, fn ->
               Hermetic.connect([identity: context.shop, server: ""] ++ base)
             end)

    assert %ArgumentError{message: "server: is not an option of a listener"} =
             assert_raise(ArgumentError, fn -> listen(identity: context.hq, server: "hq") end)
  end

  test "a listener given identity: as a function shows a renewed certificate from the next connection",
       context do
    test = self()
    {:ok, keys} = Agent.start_link(fn -> context.hq end)
    {:ok, listener} = listen(identity: fn -> Agent.get(keys, & &1) end)

    seen = fn _hello, identity ->
      send(test, {:server_showed, identity.fingerprint})
      :ok
    end

    assert {:up, first} = connect(listener, identity: context.shop, authenticate: seen)
    old = Authority.fingerprint(context.hq.certificate)
    assert_received {:server_showed, ^old}

    renewed = Authority.issue(context.authority, "hq", :server)
    Agent.update(keys, fn _ -> renewed end)
    airport = Authority.issue(context.authority, "airport")
    assert {:up, _} = connect(listener, identity: airport, authenticate: seen)
    new = Authority.fingerprint(renewed.certificate)
    assert_received {:server_showed, ^new}

    assert {:ok, {:you, "main-street", :paid}} = Hermetic.call(first, :me)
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
