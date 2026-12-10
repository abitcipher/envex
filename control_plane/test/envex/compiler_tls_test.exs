defmodule Envex.CompilerTlsTest do
  use ExUnit.Case, async: true

  import Envex.CertFixtures
  alias Envex.{Compiler, Workload}
  alias Envex.Control.V1alpha1, as: IR

  @eps [%{name: "web", port: 8080}, %{name: "websecure", port: 8443, protocol: :https}]

  defp w(name, labels) do
    %Workload{
      provider: :docker,
      id: name <> "-id",
      name: name,
      labels: Map.merge(%{"edge.enable" => "true", "edge.port" => "80"}, labels),
      networks: %{"envex_edge" => "10.0.0.1"},
      exposed_ports: [],
      created_at: ~U[2026-01-01 00:00:00Z],
      health: :none,
      state: :running
    }
  end

  defp compile(workloads, opts),
    do: Compiler.compile(workloads, [entrypoints: @eps] ++ opts)

  defp route(%{snapshot: s}, name), do: Enum.find(s.routes, &(&1.name == name))
  defp codes(%{diagnostics: d}), do: Enum.map(d, & &1.code)

  test "entrypoint protocols reach the IR" do
    %{snapshot: s} = compile([], [])

    assert [
             %IR.Entrypoint{name: "web", protocol: :ENTRYPOINT_PROTOCOL_HTTP},
             %IR.Entrypoint{name: "websecure", protocol: :ENTRYPOINT_PROTOCOL_HTTPS}
           ] =
             s.entrypoints
  end

  test "a TLS route without a certificate stays on HTTP and says why" do
    r = compile([w("shop", %{"edge.host" => "shop.test", "edge.tls" => "true"})], acme: true)

    assert r.tls_hosts == ["shop.test"]
    assert %{certificate: "", https_redirect: false} = route(r, "shop")
    assert r.snapshot.certificates == []
    assert :certificate_pending in codes(r)
    assert Enum.any?(r.diagnostics, &(&1.message =~ "once it is issued"))

    off = compile([w("shop", %{"edge.host" => "shop.test", "edge.tls" => "true"})], acme: false)
    assert Enum.any?(off.diagnostics, &(&1.message =~ "ENVEX_ACME_DIRECTORY"))
  end

  test "with a certificate: HTTPS, a redirect, and the files in the IR" do
    certs = %{"shop.test" => cert("shop.test")}

    r =
      compile([w("shop", %{"edge.host" => "shop.test", "edge.tls" => "true"})],
        certificates: certs
      )

    assert %{certificate: "shop.test", https_redirect: true} = route(r, "shop")

    assert [
             %IR.Certificate{
               name: "shop.test",
               sni_hosts: ["shop.test"],
               source:
                 {:files,
                  %IR.FileCertificate{cert_chain_path: "/certs/shop.test/1/fullchain.pem"}}
             }
           ] = r.snapshot.certificates

    refute :certificate_pending in codes(r)
  end

  test "edge.tls.redirect=false keeps plain HTTP serving too" do
    certs = %{"shop.test" => cert("shop.test")}

    r =
      compile(
        [
          w("shop", %{
            "edge.host" => "shop.test",
            "edge.tls" => "true",
            "edge.tls.redirect" => "false"
          })
        ],
        certificates: certs
      )

    assert %{certificate: "shop.test", https_redirect: false} = route(r, "shop")
  end

  test "no redirect until every host of the route is covered" do
    certs = %{"a.test" => cert("a.test")}

    r =
      compile([w("app", %{"edge.host" => "a.test,b.test", "edge.tls" => "true"})],
        certificates: certs
      )

    assert %{certificate: "a.test", https_redirect: false} = route(r, "app")
    assert r.tls_hosts == ["a.test", "b.test"]
    assert Enum.map(r.snapshot.certificates, & &1.name) == ["a.test"]
  end

  test "expired certificates are not used" do
    certs = %{"shop.test" => cert("shop.test", from: ~U[2020-01-01 00:00:00Z], days: 90)}

    r =
      compile([w("shop", %{"edge.host" => "shop.test", "edge.tls" => "true"})],
        certificates: certs
      )

    assert %{certificate: ""} = route(r, "shop")
  end

  test "wildcard hosts can't get HTTP-01 certificates" do
    r = compile([w("all", %{"edge.host" => "*.apps.test", "edge.tls" => "true"})], acme: true)
    assert r.tls_hosts == []
    assert codes(r) == [:tls_wildcard]
  end

  test "certificates of hosts no route wants are left out; non-TLS routes untouched" do
    certs = %{"old.test" => cert("old.test")}
    r = compile([w("blog", %{"edge.host" => "blog.test"})], certificates: certs)
    assert r.snapshot.certificates == []
    assert %{certificate: "", https_redirect: false} = route(r, "blog")
  end

  test "challenge answers pass through to the IR" do
    ch = %{host: "shop.test", token: "tok", key_authorization: "tok.thumb"}
    %{snapshot: s} = compile([], challenges: [ch])

    assert [%IR.HttpChallenge{host: "shop.test", token: "tok", key_authorization: "tok.thumb"}] =
             s.challenges
  end
end
