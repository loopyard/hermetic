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
