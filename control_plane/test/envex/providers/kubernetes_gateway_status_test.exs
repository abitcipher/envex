defmodule Envex.Providers.Kubernetes.GatewayStatusTest do
  use ExUnit.Case, async: true

  alias Envex.Compiler
  alias Envex.Providers.Kubernetes.{Gateway, GatewayStatus, Mapper}

  @ctl "envex.io/gateway-controller"
  @now "2026-12-09T10:00:00Z"
  @later "2026-12-09T11:00:00Z"

  defp meta(ns, name),
    do: %{
      "namespace" => ns,
      "name" => name,
      "generation" => 3,
      "resourceVersion" => "100",
      "creationTimestamp" => "2026-12-01T10:00:00Z"
    }

  defp listener(name, protocol, port, extra \\ %{}),
    do:
      Map.merge(
        %{
          "name" => name,
          "protocol" => protocol,
          "port" => port,
          "allowedRoutes" => %{"namespaces" => %{"from" => "All"}}
        },
        extra
      )

  defp https(ref), do: listener("https", "HTTPS", 443, %{"tls" => %{"certificateRefs" => [ref]}})

  defp gateway(listeners),
    do: %{
      "metadata" => meta("infra", "edge"),
      "spec" => %{"gatewayClassName" => "envex", "listeners" => listeners}
    }

  defp route(name, opts \\ []) do
    %{
      "metadata" => meta(opts[:ns] || "shop", name),
      "spec" => %{
        "parentRefs" => opts[:parents] || [%{"name" => "edge", "namespace" => "infra"}],
        "hostnames" => opts[:hostnames] || ["shop.example.com"],
        "rules" => [
          %{"backendRefs" => opts[:backends] || [%{"name" => "web", "port" => 80}]}
        ]
      },
      "status" => opts[:status] || %{}
    }
  end

  defp service(ns, name),
    do: %{
      "metadata" => %{"namespace" => ns, "name" => name},
      "spec" => %{"ports" => [%{"name" => "http", "port" => 80}]}
    }

  defp secret(ns, name), do: %{"metadata" => %{"namespace" => ns, "name" => name}}

  defp objects(gateways, routes, extra \\ []) do
    %{
      ingresses: [],
      services: [service("shop", "web"), service("other", "api")],
      slices: [
        %{
          "metadata" => %{
            "namespace" => "shop",
            "name" => "web-x",
            "labels" => %{"kubernetes.io/service-name" => "web"}
          },
          "addressType" => "IPv4",
          "ports" => [%{"name" => "http", "port" => 8080, "protocol" => "TCP"}],
          "endpoints" => [%{"addresses" => ["10.1.0.5"], "conditions" => %{"ready" => true}}]
        }
      ],
      gatewayclasses: [
        %{"metadata" => %{"name" => "envex"}, "spec" => %{"controllerName" => @ctl}},
        %{"metadata" => %{"name" => "x"}, "spec" => %{"controllerName" => "example.com/x"}}
      ],
      gateways: gateways,
      httproutes: routes,
      referencegrants: [],
      namespaces: []
    }
    |> Map.merge(Map.new(extra))
  end

  defp patches(objects, opts \\ []) do
    a = Gateway.analyze(objects, Keyword.take(opts, [:secrets]))

    GatewayStatus.patches(objects, a,
      controller: @ctl,
      addresses: Keyword.get(opts, :addresses, []),
      now: Keyword.get(opts, :now, @now)
    )
    |> Map.new()
  end

  defp cond_of(conditions, type), do: Enum.find(conditions, &(&1["type"] == type))

  # The objects as they would be after the patches.
  defp apply_patches(objects, ps) do
    Map.new(objects, fn
      {kind, list} when kind in [:gatewayclasses, :gateways, :httproutes] ->
        {kind,
         Enum.map(list, fn o ->
           ns = o["metadata"]["namespace"]
           name = o["metadata"]["name"]

           case Enum.find(ps, fn {path, _} ->
                  String.ends_with?(path, "/#{name}/status") and
                    (ns == nil or String.contains?(path, "/namespaces/#{ns}/"))
                end) do
             nil ->
               o

             {_, body} ->
               status =
                 (o["status"] || %{})
                 |> Map.merge(body["status"])
                 |> Map.reject(fn {_, v} -> is_nil(v) end)

               Map.put(o, "status", status)
           end
         end)}

      other ->
        other
    end)
  end

  test "class, gateway and route status; unchanged objects aren't written again" do
    objs =
      objects(
        [gateway([listener("http", "HTTP", 80), listener("alt", "HTTP", 8080)])],
        [route("shop")]
      )

    ps = patches(objs, addresses: ["203.0.113.7", "edge.example.com"])

    class = ps["/apis/gateway.networking.k8s.io/v1/gatewayclasses/envex/status"]
    assert cond_of(class["status"]["conditions"], "Accepted")["status"] == "True"
    refute Map.has_key?(ps, "/apis/gateway.networking.k8s.io/v1/gatewayclasses/x/status")

    gw = ps["/apis/gateway.networking.k8s.io/v1/namespaces/infra/gateways/edge/status"]
    assert gw["metadata"]["resourceVersion"] == "100"
    accepted = cond_of(gw["status"]["conditions"], "Accepted")
    assert {accepted["status"], accepted["reason"]} == {"True", "ListenersNotValid"}
    assert accepted["observedGeneration"] == 3
    assert cond_of(gw["status"]["conditions"], "Programmed")["status"] == "True"

    assert gw["status"]["addresses"] == [
             %{"type" => "IPAddress", "value" => "203.0.113.7"},
             %{"type" => "Hostname", "value" => "edge.example.com"}
           ]

    [http, alt] = gw["status"]["listeners"]
    assert http["attachedRoutes"] == 1

    assert http["supportedKinds"] == [
             %{"group" => "gateway.networking.k8s.io", "kind" => "HTTPRoute"},
             %{"group" => "gateway.networking.k8s.io", "kind" => "GRPCRoute"}
           ]

    assert cond_of(http["conditions"], "Programmed")["status"] == "True"
    assert alt["attachedRoutes"] == 0
    assert alt["supportedKinds"] == []
    assert cond_of(alt["conditions"], "Accepted")["reason"] == "PortUnavailable"

    hr = ps["/apis/gateway.networking.k8s.io/v1/namespaces/shop/httproutes/shop/status"]
    [parent] = hr["status"]["parents"]
    assert parent["controllerName"] == @ctl
    assert parent["parentRef"] == %{"name" => "edge", "namespace" => "infra"}
    assert cond_of(parent["conditions"], "Accepted")["status"] == "True"
    assert cond_of(parent["conditions"], "ResolvedRefs")["status"] == "True"

    # Written: nothing more to write, even later.
    after_write = apply_patches(objs, Map.to_list(ps))

    assert patches(after_write, addresses: ["203.0.113.7", "edge.example.com"], now: @later) ==
             %{}

    # A change keeps the lastTransitionTime of conditions that stay the same.
    # The Gateway stops taking routes from other namespaces.
    moved =
      update_in(after_write, [:gateways], fn [gw] ->
        [
          update_in(gw, ["spec", "listeners"], fn ls ->
            Enum.map(ls, &Map.put(&1, "allowedRoutes", %{"namespaces" => %{"from" => "Same"}}))
          end)
        ]
      end)

    ps2 = patches(moved, addresses: ["203.0.113.7", "edge.example.com"], now: @later)

    [parent] =
      ps2["/apis/gateway.networking.k8s.io/v1/namespaces/shop/httproutes/shop/status"]["status"][
        "parents"
      ]

    acc = cond_of(parent["conditions"], "Accepted")

    assert {acc["status"], acc["reason"], acc["lastTransitionTime"]} ==
             {"False", "NotAllowedByListeners", @later}

    assert cond_of(parent["conditions"], "ResolvedRefs")["lastTransitionTime"] == @now
  end

  test "route verdicts: namespaces, references, other controllers' entries" do
    other = %{
      "parentRef" => %{"name" => "theirs"},
      "controllerName" => "example.com/x",
      "conditions" => []
    }

    gw =
      gateway([
        listener("http", "HTTP", 80, %{"allowedRoutes" => %{"namespaces" => %{"from" => "Same"}}})
      ])

    objs =
      objects([gw], [
        route("far",
          parents: [%{"name" => "edge", "namespace" => "infra"}, %{"name" => "theirs"}]
        ),
        route("near",
          ns: "infra",
          backends: [
            %{"name" => "api", "namespace" => "other", "port" => 80},
            %{"name" => "web", "port" => 80}
          ],
          status: %{"parents" => [other]}
        ),
        route("gone",
          parents: [%{"name" => "theirs"}],
          status: %{
            "parents" => [
              other,
              %{"parentRef" => %{"name" => "edge"}, "controllerName" => @ctl, "conditions" => []}
            ]
          }
        ),
        route("untouched", parents: [%{"name" => "theirs"}])
      ])

    ps = patches(objs)
    base = "/apis/gateway.networking.k8s.io/v1/namespaces"

    [far] = ps["#{base}/shop/httproutes/far/status"]["status"]["parents"]
    assert cond_of(far["conditions"], "Accepted")["reason"] == "NotAllowedByListeners"

    [^other, near] = ps["#{base}/infra/httproutes/near/status"]["status"]["parents"]
    assert cond_of(near["conditions"], "Accepted")["status"] == "True"
    resolved = cond_of(near["conditions"], "ResolvedRefs")
    assert {resolved["status"], resolved["reason"]} == {"False", "RefNotPermitted"}
    # web isn't in infra: not found.
    assert ps["#{base}/infra/httproutes/near/status"] != nil

    # Our entry goes once the route stops naming our Gateway.
    assert ps["#{base}/shop/httproutes/gone/status"]["status"]["parents"] == [other]
    refute Map.has_key?(ps, "#{base}/shop/httproutes/untouched/status")
  end

  test "rules held back: PartiallyInvalid" do
    objs =
      objects([gateway([listener("http", "HTTP", 80)])], [
        put_in(route("x")["spec"]["rules"], [
          %{"backendRefs" => [%{"name" => "web", "port" => 80}]},
          %{
            "filters" => [
              %{"type" => "ExtensionRef", "extensionRef" => %{"kind" => "K", "name" => "n"}}
            ],
            "backendRefs" => [%{"name" => "web", "port" => 80}]
          },
          %{"backendRefs" => [%{"name" => "missing", "port" => 80}]}
        ])
      ])

    [p] =
      patches(objs)["/apis/gateway.networking.k8s.io/v1/namespaces/shop/httproutes/x/status"][
        "status"
      ]["parents"]

    assert cond_of(p["conditions"], "Accepted")["status"] == "True"
    assert cond_of(p["conditions"], "PartiallyInvalid")["message"] =~ "ExtensionRef K/n"
    assert cond_of(p["conditions"], "ResolvedRefs")["reason"] == "BackendNotFound"
  end

  test "HTTPS listener certificates from Secrets" do
    own = https(%{"name" => "shop-tls"})
    cross = https(%{"name" => "wild-tls", "namespace" => "certs"})
    path = "/apis/gateway.networking.k8s.io/v1/namespaces/infra/gateways/edge/status"

    listener_cond = fn ps ->
      cond_of(hd(ps[path]["status"]["listeners"])["conditions"], "ResolvedRefs")
    end

    # Secrets aren't read: the listener still serves, with ACME certificates.
    ps = patches(objects([gateway([own])], [route("shop")]))
    assert listener_cond.(ps)["reason"] == "InvalidCertificateRef"
    assert listener_cond.(ps)["message"] =~ "ENVEX_INGRESS_SECRETS"

    assert cond_of(hd(ps[path]["status"]["listeners"])["conditions"], "Programmed")["status"] ==
             "True"

    objs = objects([gateway([own])], [route("shop")], secrets: [secret("infra", "shop-tls")])
    assert listener_cond.(patches(objs, secrets: true))["status"] == "True"

    assert Gateway.analyze(objs, secrets: true).certificates == [
             %{namespace: "infra", secret: "shop-tls", hosts: ["shop.example.com"]}
           ]

    assert listener_cond.(
             patches(objects([gateway([own])], [route("shop")], secrets: []), secrets: true)
           )["reason"] ==
             "InvalidCertificateRef"

    # Another namespace's Secret needs a ReferenceGrant there.
    objs = objects([gateway([cross])], [route("shop")], secrets: [secret("certs", "wild-tls")])
    assert listener_cond.(patches(objs, secrets: true))["reason"] == "RefNotPermitted"

    grant = %{
      "metadata" => %{"namespace" => "certs", "name" => "g"},
      "spec" => %{
        "from" => [
          %{"group" => "gateway.networking.k8s.io", "kind" => "Gateway", "namespace" => "infra"}
        ],
        "to" => [%{"group" => "", "kind" => "Secret"}]
      }
    }

    objs = Map.put(objs, :referencegrants, [grant])
    assert listener_cond.(patches(objs, secrets: true))["status"] == "True"

    assert [%{namespace: "certs", secret: "wild-tls"}] =
             Gateway.analyze(objs, secrets: true).certificates
  end

  test "a wildcard host is served with a Secret's wildcard certificate" do
    objs =
      objects([gateway([listener("https", "HTTPS", 443)])], [
        route("w", hostnames: ["*.example.com"])
      ])

    {ws, _} = Mapper.workloads(objs)
    cert = wildcard_cert()

    %{snapshot: snap, diagnostics: diags} =
      Compiler.compile(ws, edge_network: "k8s", certificates: %{"*.example.com" => cert})

    assert [%{name: "*.example.com", sni_hosts: ["*.example.com"]}] = snap.certificates
    assert [%{certificate: "*.example.com"}] = snap.routes
    refute Enum.any?(diags, &(&1.code == :tls_wildcard))

    # Without one: HTTP only, as before.
    %{diagnostics: diags} = Compiler.compile(ws, edge_network: "k8s")
    assert Enum.any?(diags, &(&1.code == :tls_wildcard))
  end

  defp wildcard_cert do
    %Envex.Certs.Cert{
      host: "*.example.com",
      hosts: ["*.example.com"],
      chain_path: "/certs/.k8s/x/fullchain.pem",
      key_path: "/certs/.k8s/x/privkey.pem",
      not_before: ~U[2026-01-01 00:00:00Z],
      not_after: ~U[2099-01-01 00:00:00Z]
    }
  end

  test "GRPCRoutes get their own status, next to an HTTPRoute of the same name" do
    objs =
      objects([gateway([listener("http", "HTTP", 80)])], [route("web")],
        grpcroutes: [route("web", hostnames: ["rpc.example.com"])]
      )

    ps = patches(objs)
    gr = ps["/apis/gateway.networking.k8s.io/v1/namespaces/shop/grpcroutes/web/status"]
    hr = ps["/apis/gateway.networking.k8s.io/v1/namespaces/shop/httproutes/web/status"]
    assert [%{"controllerName" => @ctl, "conditions" => conds}] = gr["status"]["parents"]
    assert cond_of(conds, "Accepted")["status"] == "True"
    assert hr != nil

    gw = ps["/apis/gateway.networking.k8s.io/v1/namespaces/infra/gateways/edge/status"]
    assert [%{"attachedRoutes" => 2}] = gw["status"]["listeners"]
  end

  test "TCPRoutes get status through the v1alpha2 API" do
    tcp = listener("pg", "TCP", 15432)
    tr = route("db") |> put_in(["spec", "hostnames"], nil)
    ps = patches(objects([gateway([tcp])], [], tcproutes: [tr]))

    assert [%{"conditions" => conds}] =
             ps["/apis/gateway.networking.k8s.io/v1alpha2/namespaces/shop/tcproutes/db/status"][
               "status"
             ]["parents"]

    assert cond_of(conds, "Accepted")["status"] == "True"
    gw = ps["/apis/gateway.networking.k8s.io/v1/namespaces/infra/gateways/edge/status"]

    assert [%{"supportedKinds" => [%{"kind" => "TCPRoute"}], "attachedRoutes" => 1}] =
             gw["status"]["listeners"]
  end

  test "TLSRoutes get status through the v1 API" do
    tls = listener("tls", "TLS", 443) |> Map.put("tls", %{"mode" => "Passthrough"})
    tl = route("mail") |> put_in(["spec", "hostnames"], ["mail.example.com"])
    ps = patches(objects([gateway([tls])], [], tlsroutes: [tl]))

    assert [%{"conditions" => conds}] =
             ps["/apis/gateway.networking.k8s.io/v1/namespaces/shop/tlsroutes/mail/status"][
               "status"
             ]["parents"]

    assert cond_of(conds, "Accepted")["status"] == "True"
    gw = ps["/apis/gateway.networking.k8s.io/v1/namespaces/infra/gateways/edge/status"]

    assert [%{"supportedKinds" => [%{"kind" => "TLSRoute"}], "attachedRoutes" => 1}] =
             gw["status"]["listeners"]
  end

  test "UDPRoutes get status through the v1alpha2 API" do
    udp = listener("dns", "UDP", 5353)
    ur = route("dns") |> put_in(["spec", "hostnames"], nil)
    ps = patches(objects([gateway([udp])], [], udproutes: [ur]))

    assert [%{"conditions" => conds}] =
             ps["/apis/gateway.networking.k8s.io/v1alpha2/namespaces/shop/udproutes/dns/status"][
               "status"
             ]["parents"]

    assert cond_of(conds, "Accepted")["status"] == "True"
    gw = ps["/apis/gateway.networking.k8s.io/v1/namespaces/infra/gateways/edge/status"]

    assert [%{"supportedKinds" => [%{"kind" => "UDPRoute"}], "attachedRoutes" => 1}] =
             gw["status"]["listeners"]
  end
end
