defmodule Envex.Providers.Kubernetes.GatewayTest do
  use ExUnit.Case, async: true

  alias Envex.Compiler
  alias Envex.Control.V1alpha1, as: IR
  alias Envex.Providers.Kubernetes.{Gateway, Mapper}

  @created "2026-12-01T10:00:00Z"

  defp meta(ns, name, extra \\ %{}),
    do: Map.merge(%{"namespace" => ns, "name" => name, "creationTimestamp" => @created}, extra)

  defp class(name, controller \\ "envex.io/gateway-controller"),
    do: %{"metadata" => %{"name" => name}, "spec" => %{"controllerName" => controller}}

  defp gateway(listeners, opts \\ []) do
    %{
      "metadata" => meta(opts[:ns] || "infra", opts[:name] || "edge"),
      "spec" => %{"gatewayClassName" => opts[:class] || "envex", "listeners" => listeners}
    }
  end

  defp listener(name, protocol, port, opts \\ []) do
    %{"name" => name, "protocol" => protocol, "port" => port}
    |> then(&if(opts[:hostname], do: Map.put(&1, "hostname", opts[:hostname]), else: &1))
    |> then(
      &if(opts[:from], do: Map.put(&1, "allowedRoutes", %{"namespaces" => opts[:from]}), else: &1)
    )
  end

  defp httproute(name, rules, opts \\ []) do
    %{
      "metadata" =>
        meta(opts[:ns] || "shop", name, %{"annotations" => opts[:annotations] || %{}}),
      "spec" => %{
        "parentRefs" => opts[:parents] || [%{"name" => "edge", "namespace" => "infra"}],
        "hostnames" => opts[:hostnames] || ["shop.example.com"],
        "rules" => rules
      }
    }
  end

  defp backend(name, port, opts \\ []),
    do:
      %{"name" => name, "port" => port}
      |> then(&if(opts[:weight], do: Map.put(&1, "weight", opts[:weight]), else: &1))
      |> then(&if(opts[:ns], do: Map.put(&1, "namespace", opts[:ns]), else: &1))

  defp service(name, port, ns \\ "shop"),
    do: %{
      "metadata" => %{"namespace" => ns, "name" => name},
      "spec" => %{"type" => "ClusterIP", "ports" => [%{"name" => "http", "port" => port}]}
    }

  defp slice(svc, port, ips, ns \\ "shop"),
    do: %{
      "metadata" => %{
        "namespace" => ns,
        "name" => svc <> "-x",
        "labels" => %{"kubernetes.io/service-name" => svc}
      },
      "addressType" => "IPv4",
      "ports" => [%{"name" => "http", "port" => port, "protocol" => "TCP"}],
      "endpoints" => Enum.map(ips, &%{"addresses" => [&1], "conditions" => %{"ready" => true}})
    }

  defp objects(httproutes, extra \\ []) do
    %{
      ingresses: [],
      services: [service("web", 80), service("canary", 80)],
      slices: [slice("web", 8080, ["10.1.0.5", "10.1.0.6"]), slice("canary", 8080, ["10.1.0.9"])],
      gatewayclasses: [class("envex"), class("other", "example.com/other")],
      gateways: [
        gateway([
          listener("http", "HTTP", 80,
            hostname: "*.example.com",
            from: %{"from" => "All"}
          )
        ])
      ],
      httproutes: httproutes,
      referencegrants: [],
      namespaces: []
    }
    |> Map.merge(Map.new(extra))
  end

  defp compile(objects) do
    {ws, diags} = Mapper.workloads(objects)
    %{snapshot: snap, diagnostics: cdiags} = Compiler.compile(ws, edge_network: "k8s")
    {snap, diags, cdiags}
  end

  test "an HTTPRoute's matches become routes to its Service's pods" do
    rules = [
      %{
        "matches" => [
          %{
            "path" => %{"type" => "PathPrefix", "value" => "/api"},
            "headers" => [%{"name" => "X-Env", "value" => "canary"}],
            "queryParams" => [
              %{"type" => "RegularExpression", "name" => "v", "value" => "[0-9]+"}
            ],
            "method" => "POST"
          },
          %{"path" => %{"type" => "Exact", "value" => "/health"}}
        ],
        "backendRefs" => [backend("web", 80)]
      }
    ]

    hr = httproute("web", rules, hostnames: ["shop.example.com", "elsewhere.org"])
    {snap, diags, cdiags} = compile(objects([hr]))
    assert diags == []
    assert Enum.filter(cdiags, &(&1.level == :error)) == []

    [api, health] = Enum.sort_by(snap.routes, & &1.name)
    assert api.name == "hr-shop-web-0-0"
    # The listener's *.example.com leaves out elsewhere.org.
    assert api.hosts == ["shop.example.com"]
    assert api.path.kind == {:prefix, "/api"}
    assert api.method == "POST"
    assert [%IR.ValueMatch{name: "x-env", value: "canary", regex: false}] = api.headers
    assert [%IR.ValueMatch{name: "v", value: "[0-9]+", regex: true}] = api.query
    assert health.path.kind == {:exact, "/health"}

    [svc] = Enum.filter(snap.services, &(&1.name == api.service))

    assert Enum.map(svc.endpoints, &{&1.address, &1.port}) == [
             {"10.1.0.5", 8080},
             {"10.1.0.6", 8080}
           ]

    # The console knows where it comes from.
    assert Mapper.ingresses(objects([hr]))[{"shop/web", "hr-shop-web-0-0"}] ==
             "HTTPRoute shop/web"
  end

  test "a GRPCRoute: method matches are paths, backends spoken to over HTTP/2" do
    gr =
      httproute(
        "rpc",
        [
          %{
            "matches" => [
              %{"method" => %{"service" => "shop.v1.Cart", "method" => "Add"}},
              %{
                "method" => %{"service" => "shop.v1.Cart"},
                "headers" => [%{"name" => "X-Env", "value" => "canary"}]
              },
              %{"method" => %{"type" => "RegularExpression", "method" => "Get.*"}}
            ],
            "filters" => [
              %{
                "type" => "RequestHeaderModifier",
                "requestHeaderModifier" => %{"set" => [%{"name" => "x-via", "value" => "gw"}]}
              }
            ],
            "backendRefs" => [backend("web", 80)]
          },
          %{
            "filters" => [
              %{"type" => "URLRewrite", "urlRewrite" => %{"hostname" => "x"}}
            ],
            "backendRefs" => [backend("web", 80)]
          }
        ],
        hostnames: ["rpc.example.com"],
        annotations: %{"edge.protocol" => "http", "edge.timeout" => "1h"}
      )

    # An HTTPRoute of the same name is a different object.
    hr =
      httproute("rpc", [%{"backendRefs" => [backend("web", 80)]}], hostnames: ["web.example.com"])

    objs = objects([hr], grpcroutes: [gr])
    a = Gateway.analyze(objs)
    assert a.routes[{"shop", "rpc"}].parents |> hd() |> Map.get(:accepted) == :ok
    assert [why] = a.grpcroutes[{"shop", "rpc"}].invalid
    assert why =~ "URLRewrite is not part of GRPCRoute"
    assert [%{attached: 2}] = a.gateways[{"infra", "edge"}]

    {snap, diags, cdiags} = compile(objs)
    assert Enum.any?(diags, &(&1.message =~ "edge.protocol ignored"))
    assert Enum.filter(cdiags, &(&1.level == :error)) == []

    grpc =
      snap.routes |> Enum.filter(&String.starts_with?(&1.name, "gr-")) |> Enum.sort_by(& &1.name)

    assert Enum.map(grpc, & &1.path.kind) == [
             {:exact, "/shop.v1.Cart/Add"},
             {:regex, "/shop\\.v1\\.Cart/[^/]+"},
             {:regex, "/[^/]+/Get.*"}
           ]

    [one | _] = grpc
    assert one.hosts == ["rpc.example.com"]
    assert one.timeout_ms == 3_600_000
    assert [%IR.ValueMatch{name: "x-env"}] = Enum.at(grpc, 1).headers
    [svc] = Enum.filter(snap.services, &(&1.name == one.service))
    assert svc.protocol == :UPSTREAM_PROTOCOL_GRPC

    assert Mapper.ingresses(objs)[{"shop/web", one.name}] == "GRPCRoute shop/rpc"
  end

  test "a listener's allowedRoutes.kinds decides which route kinds attach" do
    only_http =
      gateway([
        listener("http", "HTTP", 80, from: %{"from" => "All"})
        |> Map.update!("allowedRoutes", &Map.put(&1, "kinds", [%{"kind" => "HTTPRoute"}]))
      ])

    gr = httproute("rpc", [%{"backendRefs" => [backend("web", 80)]}])
    a = Gateway.analyze(objects([], grpcroutes: [gr], gateways: [only_http]))
    assert [%{accepted: {"NotAllowedByListeners", why}}] = a.grpcroutes[{"shop", "rpc"}].parents
    assert why =~ "GRPCRoutes"
    assert a.entries == []
  end

  test "a TCPRoute forwards its TCP listener's port to its backends" do
    gw =
      gateway([
        listener("http", "HTTP", 80, from: %{"from" => "All"}),
        listener("pg", "TCP", 15432, from: %{"from" => "All"}),
        listener("low", "TCP", 80, from: %{"from" => "All"})
      ])

    tr = %{
      "metadata" =>
        meta("shop", "db", %{
          "annotations" => %{"edge.ipallow" => "10.0.0.0/8", "edge.timeout" => "5s"}
        }),
      "spec" => %{
        "parentRefs" => [%{"name" => "edge", "namespace" => "infra", "sectionName" => "pg"}],
        "rules" => [
          %{"backendRefs" => [backend("web", 80, weight: 3), backend("canary", 80, weight: 1)]}
        ]
      }
    }

    # Not on an HTTP listener; an HTTPRoute not on a TCP one.
    stray =
      put_in(tr, ["spec", "parentRefs"], [
        %{"name" => "edge", "namespace" => "infra", "sectionName" => "http"}
      ])

    stray = put_in(stray, ["metadata", "name"], "stray")

    hr =
      httproute("web", [%{"backendRefs" => [backend("web", 80)]}],
        parents: [%{"name" => "edge", "namespace" => "infra", "sectionName" => "pg"}]
      )

    objs = objects([hr], gateways: [gw], tcproutes: [tr, stray])
    a = Gateway.analyze(objs)

    [http, pg, low] = a.gateways[{"infra", "edge"}]
    assert pg.kinds == ["TCPRoute"] and pg.attached == 1
    assert http.kinds == ["HTTPRoute", "GRPCRoute"]
    assert {"PortUnavailable", _} = low.accepted
    assert [%{accepted: {"NotAllowedByListeners", _}}] = a.tcproutes[{"shop", "stray"}].parents
    assert [%{accepted: {"NotAllowedByListeners", _}}] = a.routes[{"shop", "web"}].parents

    {ws, diags} = Mapper.workloads(objs)
    assert Enum.any?(diags, &(&1.message =~ "edge.timeout is not a TCPRoute option"))

    %{snapshot: snap} =
      Compiler.compile(ws, edge_network: "k8s", tcp_public: [{15432, 15432}])

    assert [route] = snap.tcp_routes
    assert route.port == 15432 and route.public
    assert route.ip_allow == ["10.0.0.0/8"]
    assert route.name == "tcp-tr-shop-db-15432"
    [svc] = Enum.filter(snap.services, &(&1.name == route.service))

    # web's 2 pods share 3/4, canary's one pod 1/4: 3/2 against 1, scaled to 128.
    assert Enum.map(svc.endpoints, &{&1.address, &1.port, &1.weight}) == [
             {"10.1.0.5", 8080, 128},
             {"10.1.0.6", 8080, 128},
             {"10.1.0.9", 8080, 85}
           ]

    # Without the allow-list a published port is held back.
    bare = update_in(tr, ["metadata", "annotations"], &Map.delete(&1, "edge.ipallow"))
    {ws, _} = Mapper.workloads(objects([], gateways: [gw], tcproutes: [bare]))

    %{snapshot: snap, diagnostics: cd} =
      Compiler.compile(ws, edge_network: "k8s", tcp_public: [{15432, 15432}])

    assert snap.tcp_routes == []
    assert Enum.any?(cd, &(&1.message =~ "set tcp.tr-shop-db-15432.ipallow"))
  end

  test "a UDPRoute forwards its UDP listener's port to the service's UDP port" do
    gw =
      gateway([
        listener("dns", "UDP", 5353, from: %{"from" => "All"}),
        listener("wg", "UDP", 51820, from: %{"from" => "All"}),
        listener("named", "UDP", 5354, from: %{"from" => "All"}, hostname: "x.example.com")
      ])

    # DNS on 53 over both TCP and UDP: the UDPRoute picks the UDP port.
    dns_svc = %{
      "metadata" => %{"namespace" => "shop", "name" => "dns"},
      "spec" => %{
        "ports" => [
          %{"name" => "dns-tcp", "port" => 53, "protocol" => "TCP"},
          %{"name" => "dns", "port" => 53, "protocol" => "UDP"}
        ]
      }
    }

    dns_slice = %{
      "metadata" => %{
        "namespace" => "shop",
        "name" => "dns-x",
        "labels" => %{"kubernetes.io/service-name" => "dns"}
      },
      "addressType" => "IPv4",
      "ports" => [
        %{"name" => "dns-tcp", "port" => 1053, "protocol" => "TCP"},
        %{"name" => "dns", "port" => 1053, "protocol" => "UDP"}
      ],
      "endpoints" => [%{"addresses" => ["10.1.0.53"], "conditions" => %{"ready" => true}}]
    }

    ur = %{
      "metadata" =>
        meta("shop", "dns", %{
          "annotations" => %{
            "edge.ipallow" => "10.0.0.0/8",
            "edge.idle_timeout" => "20s",
            "edge.backend.tls" => "true"
          }
        }),
      "spec" => %{
        "parentRefs" => [%{"name" => "edge", "namespace" => "infra", "sectionName" => "dns"}],
        "rules" => [%{"backendRefs" => [backend("dns", 53)]}]
      }
    }

    objs =
      objects([], gateways: [gw], udproutes: [ur])
      |> Map.update!(:services, &[dns_svc | &1])
      |> Map.update!(:slices, &[dns_slice | &1])

    a = Gateway.analyze(objs)
    [dns, wg, named] = a.gateways[{"infra", "edge"}]
    assert dns.kinds == ["UDPRoute"] and dns.attached == 1
    assert {"PortUnavailable", _} = wg.accepted
    assert named.hostname == nil
    assert [%{accepted: :ok}] = a.udproutes[{"shop", "dns"}].parents

    {ws, diags} = Mapper.workloads(objs)
    assert Enum.any?(diags, &(&1.message =~ "edge.backend.tls is not a UDPRoute option"))

    %{snapshot: snap} = Compiler.compile(ws, edge_network: "k8s", udp_public: [{5353, 5353}])

    assert [route] = snap.udp_routes
    assert route.name == "udp-ur-shop-dns-5353"
    assert route.port == 5353 and route.public and route.idle_timeout_ms == 20_000
    assert snap.tcp_routes == []
    [svc] = Enum.filter(snap.services, &(&1.name == route.service))
    assert Enum.map(svc.endpoints, &{&1.address, &1.port}) == [{"10.1.0.53", 1053}]
    assert Mapper.ingresses(objs)[{:udp, route.name}] == "UDPRoute shop/dns"
  end

  test "a TLSRoute passes its hostnames through on a Passthrough TLS listener" do
    passthrough = &Map.put(&1, "tls", %{"mode" => "Passthrough"})

    gw =
      gateway([
        listener("https", "HTTPS", 443, from: %{"from" => "All"}),
        passthrough.(
          listener("tls", "TLS", 443, hostname: "*.example.com", from: %{"from" => "All"})
        ),
        passthrough.(listener("alt", "TLS", 9443, from: %{"from" => "All"})),
        Map.put(listener("term", "TLS", 8443, from: %{"from" => "All"}), "tls", %{
          "mode" => "Terminate"
        })
      ])

    tl = %{
      "metadata" => meta("shop", "mail"),
      "spec" => %{
        "parentRefs" => [%{"name" => "edge", "namespace" => "infra"}],
        "hostnames" => ["Mail.example.com", "mail.other.org"],
        "rules" => [%{"backendRefs" => [backend("web", 80)]}]
      }
    }

    objs = objects([], gateways: [gw], tlsroutes: [tl])
    a = Gateway.analyze(objs)

    [https, tls, alt, term] = a.gateways[{"infra", "edge"}]
    assert tls.kinds == ["TLSRoute"] and tls.attached == 1 and alt.attached == 1
    assert https.attached == 0, "an HTTPS listener takes no TLSRoutes"

    assert {"UnsupportedValue", "TLS listeners are served in Passthrough mode only"} =
             term.accepted

    assert [%{accepted: :ok}] = a.tlsroutes[{"shop", "mail"}].parents

    {ws, _} = Mapper.workloads(objs)

    %{snapshot: snap} =
      Compiler.compile(ws,
        edge_network: "k8s",
        tcp_public: [{9443, 9443}],
        entrypoints: [
          %{name: "web", port: 8080},
          %{name: "websecure", port: 8443, protocol: :https}
        ]
      )

    routes = Map.new(snap.tcp_routes, &{&1.name, &1})

    # On 443 (envex's HTTPS port inside the pod: 8443) only the names the
    # listener's hostname allows; on 9443 every hostname of the route.
    assert %{port: 8443, sni_hosts: ["mail.example.com"], public: false} =
             routes["tcp-tl-shop-mail-443"]

    # 9443 is published: without edge.ipallow it is held back.
    refute Map.has_key?(routes, "tcp-tl-shop-mail-9443")
  end

  test "weighted backendRefs share one route in proportion" do
    rules = [
      %{
        "backendRefs" => [
          backend("web", 80, weight: 90),
          backend("canary", 80, weight: 10)
        ]
      }
    ]

    {snap, diags, _} = compile(objects([httproute("split", rules)]))
    assert diags == []
    [route] = snap.routes
    [svc] = snap.services
    assert svc.name == route.service

    weights = Map.new(svc.endpoints, &{&1.address, &1.weight})
    # web: 90 over 2 pods (45 each), canary: 10 on 1 pod.
    assert weights == %{"10.1.0.5" => 128, "10.1.0.6" => 128, "10.1.0.9" => 28}

    # Weight 0 takes a backend out.
    rules0 = [%{"backendRefs" => [backend("web", 80), backend("canary", 80, weight: 0)]}]
    {snap, _, _} = compile(objects([httproute("split", rules0)]))
    assert [%{endpoints: eps}] = snap.services
    assert Enum.map(eps, & &1.address) == ["10.1.0.5", "10.1.0.6"]
  end

  test "filters: headers, rewrites and redirects" do
    rules = [
      %{
        "matches" => [%{"path" => %{"value" => "/old"}}],
        "filters" => [
          %{
            "type" => "RequestRedirect",
            "requestRedirect" => %{
              "scheme" => "https",
              "path" => %{"type" => "ReplacePrefixMatch", "replacePrefixMatch" => "/new"},
              "statusCode" => 301
            }
          }
        ]
      },
      %{
        "matches" => [%{"path" => %{"value" => "/app"}}],
        "filters" => [
          %{
            "type" => "RequestHeaderModifier",
            "requestHeaderModifier" => %{
              "set" => [%{"name" => "X-Env", "value" => "prod"}],
              "add" => [%{"name" => "X-Tag", "value" => "a"}],
              "remove" => ["X-Debug"]
            }
          },
          %{
            "type" => "URLRewrite",
            "urlRewrite" => %{
              "hostname" => "internal.example",
              "path" => %{"type" => "ReplacePrefixMatch", "replacePrefixMatch" => "/"}
            }
          },
          %{
            "type" => "RequestMirror",
            "requestMirror" => %{"backendRef" => backend("canary", 80)}
          }
        ],
        "backendRefs" => [backend("web", 80)]
      }
    ]

    {snap, diags, cdiags} = compile(objects([httproute("f", rules)]))
    assert diags == []
    assert Enum.filter(cdiags, &(&1.level == :error)) == []

    routes = Map.new(snap.routes, &{&1.name, &1})
    redirect = routes["hr-shop-f-0-0"]
    assert redirect.service == ""

    assert %IR.Redirect{scheme: "https", host: "", prefix: "/new", path: "", code: 301} =
             redirect.redirect

    app = routes["hr-shop-f-1-0"]
    assert app.host_rewrite == "internal.example"
    assert app.path_rewrite == "/"
    p = app.policy

    assert Enum.map(p.request_headers_set, &{&1.name, &1.value, &1.append}) == [
             {"x-env", "prod", false},
             {"x-tag", "a", true}
           ]

    assert p.request_headers_remove == ["x-debug"]
    # RequestMirror: copies to the canary Service, which has no route.
    assert [%IR.RouteMirror{service: "hr-shop-f-1-m0", percent: 100}] = app.mirrors
    mirror = Enum.find(snap.services, &(&1.name == "hr-shop-f-1-m0"))
    assert [%{address: "10.1.0.9", port: 8080}] = mirror.endpoints
    refute Enum.any?(snap.routes, &(&1.name == "hr-shop-f-1-m0"))
  end

  test "RequestMirror: percent and fraction; a mirror that can't be used is a warning" do
    mirror = fn ref, extra ->
      %{"type" => "RequestMirror", "requestMirror" => Map.put(extra, "backendRef", ref)}
    end

    rules = [
      %{
        "filters" => [
          mirror.(backend("canary", 80), %{"percent" => 25}),
          mirror.(backend("canary", 80), %{
            "fraction" => %{"numerator" => 1, "denominator" => 1000}
          }),
          mirror.(backend("gone", 80), %{}),
          mirror.(backend("web", 80), %{"percent" => 0})
        ],
        "backendRefs" => [backend("web", 80)]
      },
      %{
        "matches" => [%{"path" => %{"value" => "/old"}}],
        "filters" => [
          %{"type" => "RequestRedirect", "requestRedirect" => %{"hostname" => "b.example.com"}},
          mirror.(backend("canary", 80), %{})
        ]
      }
    ]

    {snap, diags, cdiags} = compile(objects([httproute("m", rules)]))
    routes = Map.new(snap.routes, &{&1.name, &1})

    assert [%{service: "hr-shop-m-0-m0", percent: 25}, %{service: "hr-shop-m-0-m1", percent: 1}] =
             routes["hr-shop-m-0-0"].mirrors

    assert routes["hr-shop-m-1-0"].mirrors == []
    msgs = Enum.map(diags ++ cdiags, & &1.message)
    assert Enum.any?(msgs, &(&1 =~ "RequestMirror on a redirect copies nothing"))
    # The missing Service is waited for (BackendNotFound): its mirror has no endpoints yet.
    assert Enum.filter(cdiags, &(&1.level == :error)) == []
  end

  test "edge.* annotations add envex options; the spec's own fields win" do
    hr =
      httproute("a", [%{"backendRefs" => [backend("web", 80)]}],
        annotations: %{"edge.ratelimit" => "10/s", "edge.path" => "/x", "edge.bogus" => "1"}
      )

    {snap, diags, _} = compile(objects([hr]))
    assert Enum.map(diags, & &1.code) == [:k8s_annotation, :k8s_annotation]
    [route] = snap.routes
    assert route.path.kind == {:prefix, "/"}
    assert route.policy.rate_limit
  end

  test "HTTP and HTTPS listeners: tls without the redirect" do
    gw =
      gateway([
        listener("http", "HTTP", 80, from: %{"from" => "All"}),
        listener("https", "HTTPS", 443, from: %{"from" => "All"}),
        listener("odd", "HTTP", 8081),
        listener("sctp", "SCTP", 5432)
      ])

    {ws, diags} =
      Mapper.workloads(
        objects([httproute("t", [%{"backendRefs" => [backend("web", 80)]}])],
          gateways: [gw]
        )
      )

    assert Enum.count(diags, &(&1.code == :gateway_listener)) == 2
    [w | _] = ws
    assert w.labels["edge.routes.hr-shop-t-0-0.tls"] == "true"
    assert w.labels["edge.routes.hr-shop-t-0-0.tls.redirect"] == "false"
  end

  test "only our GatewayClass, allowed namespaces and granted backends" do
    hr = httproute("r", [%{"backendRefs" => [backend("web", 80)]}])

    # Another controller's Gateway: not ours, nothing said.
    other = gateway([listener("http", "HTTP", 80)], class: "other")
    assert {[], []} = Mapper.workloads(objects([hr], gateways: [other]))

    # Same-namespace listener (the default): the route lives in "shop".
    same = gateway([listener("http", "HTTP", 80)])
    {[], [d]} = Mapper.workloads(objects([hr], gateways: [same]))
    assert d.message =~ "doesn't allow HTTPRoutes from namespace shop"

    # A selector on namespace labels.
    sel = %{"from" => "Selector", "selector" => %{"matchLabels" => %{"team" => "shop"}}}
    gw = gateway([listener("http", "HTTP", 80, from: sel)])
    ns = [%{"metadata" => %{"name" => "shop", "labels" => %{"team" => "shop"}}}]
    {ws, []} = Mapper.workloads(objects([hr], gateways: [gw], namespaces: ns))
    assert length(ws) == 2

    # A Service in another namespace needs a ReferenceGrant there.
    cross = httproute("x", [%{"backendRefs" => [backend("db", 80, ns: "data")]}])

    objs =
      objects([cross],
        services: [service("db", 80, "data")],
        slices: [slice("db", 5000, ["10.2.0.1"], "data")]
      )

    {[], diags} = Mapper.workloads(objs)
    assert Enum.any?(diags, &(&1.message =~ "no ReferenceGrant"))

    grant = %{
      "metadata" => %{"namespace" => "data", "name" => "shop-to-db"},
      "spec" => %{
        "from" => [
          %{"group" => "gateway.networking.k8s.io", "kind" => "HTTPRoute", "namespace" => "shop"}
        ],
        "to" => [%{"group" => "", "kind" => "Service"}]
      }
    }

    {[w], []} = Mapper.workloads(%{objs | referencegrants: [grant]})
    assert w.networks == %{"k8s" => "10.2.0.1"}
  end

  test "unsupported filters hold the rule back" do
    rules = [
      %{
        "filters" => [
          %{"type" => "ExtensionRef", "extensionRef" => %{"kind" => "Auth", "name" => "x"}}
        ],
        "backendRefs" => [backend("web", 80)]
      }
    ]

    {[], [d]} = Mapper.workloads(objects([httproute("e", rules)]))
    assert d.level == :error
    assert d.message =~ "rule held back"
  end

  test "hostname intersection" do
    assert Gateway.intersect([], nil) == ["*"]
    assert Gateway.intersect([], "*.a.test") == ["*.a.test"]
    assert Gateway.intersect(["x.a.test"], nil) == ["x.a.test"]
    assert Gateway.intersect(["x.a.test", "a.test", "b.test"], "*.a.test") == ["x.a.test"]
    assert Gateway.intersect(["*.a.test"], "x.a.test") == ["x.a.test"]
    assert Gateway.intersect(["*.x.a.test"], "*.a.test") == ["*.x.a.test"]
    assert Gateway.intersect(["*.a.test"], "*.a.test") == ["*.a.test"]
  end

  test "durations" do
    assert Gateway.duration_ms("1h30m") == {:ok, 5_400_000}
    assert Gateway.duration_ms("500ms") == {:ok, 500}
    assert Gateway.duration_ms("10s") == {:ok, 10_000}
    assert Gateway.duration_ms("10") == :error
    assert Gateway.duration_ms("1x") == :error
  end
end
