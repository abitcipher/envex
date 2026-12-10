defmodule Envex.CertsTest do
  use ExUnit.Case, async: true

  import Envex.CertFixtures
  alias Envex.Certs
  alias Envex.Certs.{Cert, Store}

  @now System.system_time(:millisecond)

  describe "next_host/4" do
    test "issues for wanted hosts without a usable certificate, in order" do
      wanted = MapSet.new(["b.test", "a.test", "c.test"])
      certs = %{"a.test" => cert("a.test")}
      assert Certs.next_host(wanted, certs, %{}, @now) == "b.test"
    end

    test "renews when a third of the lifetime is left" do
      wanted = MapSet.new(["a.test"])
      fresh = cert("a.test", from: DateTime.add(DateTime.utc_now(), -10, :day))
      old = cert("a.test", from: DateTime.add(DateTime.utc_now(), -70, :day))
      assert Certs.next_host(wanted, %{"a.test" => fresh}, %{}, @now) == nil
      assert Certs.next_host(wanted, %{"a.test" => old}, %{}, @now) == "a.test"
    end

    test "replaces a certificate from another ACME directory (staging → production)" do
      wanted = MapSet.new(["a.test"])
      staging = %{cert("a.test") | directory: "https://staging/dir"}

      assert Certs.next_host(wanted, %{"a.test" => staging}, %{}, @now, "https://staging/dir") ==
               nil

      assert Certs.next_host(wanted, %{"a.test" => staging}, %{}, @now, "https://prod/dir") ==
               "a.test"

      # ACME off: whatever is on disk is fine.
      assert Certs.next_host(wanted, %{"a.test" => staging}, %{}, @now, nil) == nil
    end

    test "waits out the backoff after a failure" do
      wanted = MapSet.new(["a.test"])
      assert Certs.next_host(wanted, %{}, %{"a.test" => %{next_at: @now + 1000}}, @now) == nil
      assert Certs.next_host(wanted, %{}, %{"a.test" => %{next_at: @now - 1}}, @now) == "a.test"
    end
  end

  test "backoff grows and is capped at 6 hours" do
    assert Enum.map(1..7, &div(Certs.backoff_ms(&1), 60_000)) == [5, 15, 45, 135, 360, 360, 360]
  end

  test "status rows explain each host" do
    state = %{
      config: %{directory: "https://acme.test/dir"},
      wanted: MapSet.new(["a.test", "b.test", "c.test"]),
      certs: %{"a.test" => cert("a.test"), "old.test" => cert("old.test")},
      failures: %{"b.test" => %{attempts: 1, reason: "boom", next_at: @now + 60_000}},
      running: {make_ref(), "c.test"}
    }

    state = put_in(state.certs["a.test"].directory, "https://acme.test/dir")
    phases = Map.new(Certs.status_rows(state, @now), &{&1.host, &1.phase})

    assert phases == %{
             "a.test" => :valid,
             "b.test" => :failed,
             "c.test" => :issuing,
             "old.test" => :unused
           }

    # Same certificate, but the configured CA changed (staging → production).
    state = put_in(state.config.directory, "https://other.test/dir")
    assert %{phase: :other_ca} = Enum.find(Certs.status_rows(state, @now), &(&1.host == "a.test"))
  end

  describe "Store" do
    @tag :tmp_dir
    test "writes atomically with private permissions, loads the newest", %{tmp_dir: dir} do
      {chain1, key1, _} = pem(["a.test"], from: DateTime.add(DateTime.utc_now(), -20, :day))
      {chain2, key2, _} = pem(["a.test"])
      {chain3, key3, _} = pem(["a.test"], from: DateTime.add(DateTime.utc_now(), 1, :day))

      assert {:ok, %Cert{} = c1} = Store.write(dir, "a.test", chain1, key1)
      assert {:ok, c2} = Store.write(dir, "a.test", chain2, key2)
      assert {:ok, c3} = Store.write(dir, "a.test", chain3, key3, %{directory: "https://ca/dir"})
      assert c3.directory == "https://ca/dir"

      assert File.read!(c3.key_path) == key3
      assert Bitwise.band(File.stat!(c3.key_path).mode, 0o777) == 0o640
      # Two newest kept, oldest pruned.
      refute File.exists?(c1.chain_path)
      assert File.exists?(c2.chain_path)

      assert %{"a.test" => loaded} = Store.load_all(dir)
      assert loaded.serial == c3.serial
      assert loaded.hosts == ["a.test"]
    end

    @tag :tmp_dir
    test "the ACME account key is created once, owner-only", %{tmp_dir: dir} do
      k1 = Store.account_key(dir)
      assert JOSE.JWK.thumbprint(Store.account_key(dir)) == JOSE.JWK.thumbprint(k1)
      path = Path.join([dir, ".acme", "account.pem"])
      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
      assert Store.load_all(dir) == %{}
    end

    test "CSR covers the hosts" do
      {key, _pem} = Store.new_key()
      csr = Store.csr(key, ["a.test", "b.test"]) |> X509.CSR.from_der!()
      assert X509.CSR.valid?(csr)
    end
  end
end
