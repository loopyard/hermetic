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
