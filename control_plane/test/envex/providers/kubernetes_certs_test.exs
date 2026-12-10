defmodule Envex.Providers.Kubernetes.CertsTest do
  use ExUnit.Case, async: true

  alias Envex.Providers.Kubernetes.Certs

  @moduletag :tmp_dir

  defp secret(names, opts \\ []) do
    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      X509.Certificate.self_signed(key, "/CN=#{hd(names)}",
        extensions: [subject_alt_name: X509.Certificate.Extension.subject_alt_name(names)],
        validity: opts[:validity] || 30
      )

    %{
      "data" => %{
        "tls.crt" => Base.encode64(X509.Certificate.to_pem(cert)),
        "tls.key" => Base.encode64(X509.PrivateKey.to_pem(key))
      }
    }
  end

  defp ref(hosts, secret \\ "web-tls"), do: %{namespace: "shop", secret: secret, hosts: hosts}

  test "writes the certificate where Envoy reads it, one Cert per covered host", %{tmp_dir: dir} do
    s = secret(["shop.example.com", "*.cdn.example.com"])

    {certs, diags} =
      Certs.sync(
        [ref(["shop.example.com", "img.cdn.example.com", "other.example.com"])],
        %{{"shop", "web-tls"} => s},
        dir
      )

    assert Map.keys(certs) |> Enum.sort() == ["img.cdn.example.com", "shop.example.com"]

    assert [%{code: :k8s_secret, message: "the certificate doesn't cover other.example.com" <> _}] =
             diags

    c = certs["shop.example.com"]
    assert File.read!(c.chain_path) =~ "BEGIN CERTIFICATE"
    assert Bitwise.band(File.stat!(c.key_path).mode, 0o777) == 0o640
    assert Envex.Certs.Cert.usable?(certs["img.cdn.example.com"], "img.cdn.example.com")

    # Unchanged: the same files, not rewritten.
    mtime = File.stat!(c.key_path).mtime

    {%{"shop.example.com" => ^c}, _} =
      Certs.sync([ref(["shop.example.com"])], %{{"shop", "web-tls"} => s}, dir)

    assert File.stat!(c.key_path).mtime == mtime
  end

  test "a missing or broken secret is a diagnostic; unnamed ones are removed", %{tmp_dir: dir} do
    {_, []} =
      Certs.sync(
        [ref(["a.example.com"])],
        %{{"shop", "web-tls"} => secret(["a.example.com"])},
        dir
      )

    assert File.ls!(Path.join([dir, "shop"])) == ["web-tls"]

    {certs, [d1, d2]} =
      Certs.sync(
        [ref(["a.example.com"], "gone"), ref(["b.example.com"], "bad")],
        %{{"shop", "bad"} => %{"data" => %{"tls.crt" => "!!"}}},
        dir
      )

    assert certs == %{}
    assert d1.message =~ "not found"
    assert d2.message =~ "tls.crt"
    refute File.exists?(Path.join([dir, "shop", "web-tls"]))
  end
end
