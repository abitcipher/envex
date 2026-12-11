defmodule Envex.RemoteTest do
  # Uses the environment (ENVEX_DATA_DIR, ENVEX_REMOTE_HOST): not async.
  use ExUnit.Case, async: false

  alias Envex.Remote

  setup do
    dir = Path.join(System.tmp_dir!(), "envex-remote-#{System.unique_integer([:positive])}")

    old =
      Map.new(~w(ENVEX_DATA_DIR ENVEX_REMOTE_HOST ENVEX_REMOTE_PORT), &{&1, System.get_env(&1)})

    System.put_env("ENVEX_DATA_DIR", dir)
    System.put_env("ENVEX_REMOTE_HOST", "envex.example.test")
    System.put_env("ENVEX_REMOTE_PORT", "18443")

    on_exit(fn ->
      File.rm_rf!(dir)
      for {k, v} <- old, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end)

    %{dir: dir}
  end

  test "closed until a server has a certificate; then listed by fingerprint", %{dir: dir} do
    assert Remote.access() == nil
    assert {:error, _} = Remote.issue("main")
    assert {:error, _} = Remote.issue("Bad Name")

    {:ok, %{cert_pem: cert, key_pem: key, ca_pem: ca}} = Remote.issue("eu-2")
    assert key =~ "BEGIN PRIVATE KEY"
    assert File.stat!(Path.join(dir, "remote/ca.key")).mode |> Bitwise.band(0o777) == 0o600

    access = Remote.access()
    assert access.ca_pem == ca
    [%{name: "eu-2", cert_sha256: fp}] = access.servers
    der = cert |> X509.Certificate.from_pem!() |> X509.Certificate.to_der()
    assert fp == :crypto.hash(:sha256, der) |> Base.encode16(case: :lower)

    # The server certificate names the host remote Envoys connect to.
    server = X509.Certificate.from_pem!(access.server_cert_pem)
    {:Extension, _, _, names} = X509.Certificate.extension(server, :subject_alt_name)
    assert {:dNSName, ~c"envex.example.test"} in names

    # Re-issuing replaces the certificate; revoking removes the server.
    {:ok, %{cert_pem: cert2}} = Remote.issue("eu-2")
    refute cert2 == cert
    assert [%{cert_sha256: fp2}] = Remote.access().servers
    refute fp2 == fp
    assert :ok = Remote.revoke("eu-2")
    assert Remote.access() == nil
    assert {:error, :unknown_server} = Remote.revoke("eu-2")
  end

  test "a kit: bootstrap pointing at this server, compose, certificates", %{dir: dir} do
    out = Path.join(dir, "kit")
    {:ok, ^out} = Remote.kit("eu-2", out)
    envoy = File.read!(Path.join(out, "envoy.yaml"))
    assert envoy =~ "address: envex.example.test, port_value: 18443"
    assert envoy =~ "cluster: eu-2"
    refute envoy =~ "__"
    compose = File.read!(Path.join(out, "compose.yaml"))
    assert compose =~ "--service-cluster, eu-2"
    refute compose =~ "__"
    refute compose =~ "build:"
    # The images: this server's versions.
    assert compose =~ "image: #{Remote.agent_image()}"
    assert compose =~ "image: #{Remote.tunnel_image()}"
    assert File.stat!(Path.join(out, "tls/tls.key")).mode |> Bitwise.band(0o777) == 0o600
    assert {:ok, _} = YamlElixir.read_from_string(envoy)
  end
end
