defmodule Envex.Providers.Kubernetes.ClientTest do
  use ExUnit.Case, async: true

  alias Envex.Providers.Kubernetes.Client

  @moduletag :tmp_dir

  defp ca_pem do
    key = X509.PrivateKey.new_ec(:secp256r1)
    cert = X509.Certificate.self_signed(key, "/CN=test-ca", template: :root_ca)
    {X509.Certificate.to_pem(cert), X509.PrivateKey.to_pem(key)}
  end

  defp write(dir, user) do
    {ca, _} = ca_pem()

    yaml = """
    apiVersion: v1
    kind: Config
    current-context: test
    contexts:
      - name: test
        context: {cluster: c1, user: u1}
      - name: other
        context: {cluster: c2, user: u1}
    clusters:
      - name: c1
        cluster:
          server: https://127.0.0.1:6443/
          certificate-authority-data: #{Base.encode64(ca)}
      - name: c2
        cluster: {server: https://elsewhere:6443}
    users:
      - name: u1
        user: #{user}
    """

    path = Path.join(dir, "config")
    File.write!(path, yaml)
    path
  end

  test "token user", %{tmp_dir: dir} do
    assert {:ok, conn} = Client.kubeconfig(write(dir, "{token: abc123}"))
    assert conn.server == "https://127.0.0.1:6443"
    assert conn.token.() == "abc123"
    assert [verify: :verify_peer, cacerts: [der]] = conn.transport
    assert is_binary(der)
  end

  test "client certificate user", %{tmp_dir: dir} do
    {cert, key} = ca_pem()

    user =
      "{client-certificate-data: #{Base.encode64(cert)}, client-key-data: #{Base.encode64(key)}}"

    assert {:ok, conn} = Client.kubeconfig(write(dir, user))
    assert conn.token.() == nil
    assert {:ECPrivateKey, _} = conn.transport[:key]
    assert is_binary(conn.transport[:cert])
  end

  test "problems are messages", %{tmp_dir: dir} do
    assert {:error, msg} = Client.kubeconfig(write(dir, "{exec: {command: aws}}"))
    assert msg =~ "exec plugin"
    assert {:error, msg} = Client.kubeconfig(Path.join(dir, "nope"))
    assert msg =~ "cannot read kubeconfig"
  end
end
