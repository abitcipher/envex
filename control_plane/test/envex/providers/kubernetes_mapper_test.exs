defmodule Envex.Providers.Kubernetes.MapperTest do
  use ExUnit.Case, async: true

  alias Envex.Providers.Kubernetes.Mapper
  alias Envex.{Compiler, Labels}

  defp ingress(name, rules, opts \\ []) do
    %{
      "metadata" => %{
        "namespace" => opts[:ns] || "shop",
        "name" => name,
        "creationTimestamp" => opts[:created] || "2026-12-01T10:00:00Z",
        "annotations" => opts[:annotations] || %{}
      },
      "spec" =>
        %{"ingressClassName" => Keyword.get(opts, :class, "envex"), "rules" => rules}
        |> then(&if(opts[:tls], do: Map.put(&1, "tls", [%{"hosts" => opts[:tls]}]), else: &1))
    }
  end

  defp rule(host, paths), do: %{"host" => host, "http" => %{"paths" => paths}}

  defp path(p, svc, port, type \\ "Prefix"),
    do: %{
      "path" => p,
      "pathType" => type,
      "backend" => %{
        "service" => %{
          "name" => svc,
          "port" => if(is_integer(port), do: %{"number" => port}, else: %{"name" => port})
        }
      }
    }

  defp service(name, ports, opts \\ []) do
    %{
      "metadata" => %{
        "namespace" => opts[:ns] || "shop",
        "name" => name,
        "annotations" => opts[:annotations] || %{}
      },
      "spec" => %{"type" => opts[:type] || "ClusterIP", "ports" => ports}
    }
  end

  defp slice(svc, port_name, port, endpoints, opts \\ []) do
    %{
      "metadata" => %{
        "namespace" => opts[:ns] || "shop",
        "name" => svc <> "-abc",
        "labels" => %{"kubernetes.io/service-name" => svc}
      },
      "addressType" => "IPv4",
      "ports" => [%{"name" => port_name, "port" => port, "protocol" => "TCP"}],
      "endpoints" => endpoints
    }
  end

  defp ep(ip, pod, conditions \\ %{"ready" => true}),
    do: %{
      "addresses" => [ip],
      "conditions" => conditions,
      "targetRef" => %{"kind" => "Pod", "name" => pod}
    }

  defp web_objects(extra \\ []) do
    %{
      ingresses: [
        ingress(
          "web",
          [rule("shop.example.com", [path("/", "web", 80), path("/api", "api", "http")])],
          tls: ["shop.example.com"],
          annotations: %{"edge.ratelimit" => "10/s"}
        )
      ],
      services: [
        service("web", [%{"name" => "", "port" => 80, "targetPort" => 8080}]),
        service("api", [%{"name" => "http", "port" => 9000, "targetPort" => "http"}],
          annotations: %{"edge.timeout" => "30s"}
        )
      ],
      slices: [
        slice("web", "", 8080, [ep("10.1.0.5", "web-1"), ep("10.1.0.6", "web-2")]),
        slice("api", "http", 3000, [ep("10.1.1.7", "api-1")])
      ]
    }
    |> Map.merge(Map.new(extra))
  end

  test "each ready address becomes a workload with the routes to it" do
    {ws, diags} = Mapper.workloads(web_objects())
    assert diags == []

    web = Enum.filter(ws, &(&1.source == "shop/web"))
    assert Enum.map(web, & &1.networks) == [%{"k8s" => "10.1.0.5"}, %{"k8s" => "10.1.0.6"}]
    assert Enum.map(web, & &1.name) == ["web-1", "web-2"]

    [w | _] = web
    assert w.provider == :kubernetes
    assert w.group_hint == "shop-web"
    assert w.labels["edge.enable"] == "true"
    assert w.labels["edge.routes.web-0-0.host"] == "shop.example.com"
    assert w.labels["edge.routes.web-0-0.path"] == "/"
    assert w.labels["edge.routes.web-0-0.port"] == "8080"
    assert w.labels["edge.routes.web-0-0.tls"] == "true"
    assert w.labels["edge.routes.web-0-0.ratelimit"] == "10/s"

    {:ok, [spec], []} = Labels.parse(w.labels)
    assert spec.hosts == ["shop.example.com"]
    assert spec.port == 8080
    assert spec.tls == true

    # Named Service port, its own annotations, the Ingress's on top.
    [api] = Enum.filter(ws, &(&1.source == "shop/api"))
    assert api.labels["edge.routes.web-0-1.port"] == "3000"
    # Prefix /api: whole path elements, /api and /api/…, never /apix.
    assert api.labels["edge.routes.web-0-1.path"] == "/api/"
    assert api.labels["edge.routes.web-0-1e.path.exact"] == "/api"
    assert api.labels["edge.routes.web-0-1e.port"] == "3000"
    assert api.labels["edge.routes.web-0-1.timeout"] == "30s"
    assert api.labels["edge.routes.web-0-1.ratelimit"] == "10/s"
  end

  test "the compiler routes them like containers" do
    {ws, _} = Mapper.workloads(web_objects())
    %{snapshot: snap, diagnostics: diags} = Compiler.compile(ws, edge_network: "k8s")
    assert Enum.filter(diags, &(&1.level == :error)) == []

    endpoints =
      snap.services
      |> Enum.flat_map(& &1.endpoints)
      |> Enum.map(&{&1.address, &1.port})
      |> Enum.sort()

    assert endpoints == [
             {"10.1.0.5", 8080},
             {"10.1.0.6", 8080},
             {"10.1.1.7", 3000},
             {"10.1.1.7", 3000}
           ]

    paths = snap.routes |> Enum.map(&{&1.name, &1.path}) |> Enum.sort()
    assert length(paths) == 3
  end

  test "other classes, the old annotation, exact paths" do
    objects =
      web_objects(
        ingresses: [
          ingress("theirs", [rule("a.example.com", [path("/", "web", 80)])], class: "nginx"),
          ingress("old", [rule("b.example.com", [path("/x", "web", 80, "Exact")])],
            class: nil,
            annotations: %{"kubernetes.io/ingress.class" => "envex"}
          )
        ]
      )

    {ws, []} = Mapper.workloads(objects)

    hosts =
      ws |> Enum.flat_map(&Map.to_list(&1.labels)) |> Enum.filter(fn {k, _} -> k =~ ".host" end)

    assert Enum.uniq(Enum.map(hosts, &elem(&1, 1))) == ["b.example.com"]
    assert hd(ws).labels["edge.routes.old-0-0.path.exact"] == "/x"
    refute Map.has_key?(hd(ws).labels, "edge.routes.old-0-0.path")

    # No class at all: ours only when envex is the default class.
    classless = ingress("none", [rule("c.example.com", [path("/", "web", 80)])], class: nil)
    with_none = %{objects | ingresses: [classless]}
    assert {[], []} = Mapper.workloads(with_none)
    assert {[_, _], []} = Mapper.workloads(with_none, default_class: true)

    assert {[_, _], []} = Mapper.workloads(objects, class: "nginx")

    # No class at all: ours only when envex is the default class.
    classless = ingress("none", [rule("c.example.com", [path("/", "web", 80)])], class: nil)
    with_none = %{objects | ingresses: [classless]}
    assert {[], []} = Mapper.workloads(with_none)
    assert {[_, _], []} = Mapper.workloads(with_none, default_class: true)
  end

  test "terminating addresses drain, unready ones start, gone ones disappear" do
    objects =
      web_objects(
        slices: [
          slice("web", "", 8080, [
            ep("10.1.0.5", "a", %{"ready" => true}),
            ep("10.1.0.6", "b", %{"ready" => false, "serving" => true, "terminating" => true}),
            ep("10.1.0.7", "c", %{"ready" => false}),
            ep("10.1.0.8", "d", %{"ready" => false, "serving" => false, "terminating" => true})
          ]),
          slice("api", "http", 3000, [ep("10.1.1.7", "api-1")])
        ]
      )

    {ws, []} = Mapper.workloads(objects)

    web =
      ws |> Enum.filter(&(&1.source == "shop/web")) |> Map.new(&{&1.name, {&1.state, &1.health}})

    assert web == %{
             "a" => {:running, :none},
             "b" => {:draining, :none},
             "c" => {:running, :starting}
           }
  end

  test "problems are diagnostics, never crashes" do
    objects = %{
      ingresses: [
        ingress(
          "bad",
          [
            rule("ok.example.com", [path("/", "missing", 80)]),
            rule("ok.example.com", [path("/p", "web", 81)]),
            rule("ok.example.com", [path("/q", "ext", 80)]),
            rule("ok.example.com", [
              %{"path" => "/r", "pathType" => "Prefix", "backend" => %{"resource" => %{}}}
            ])
          ],
          annotations: %{"edge.host" => "evil.example.com", "edge.bogus" => "1"}
        )
      ],
      services: [
        service("web", [%{"name" => "", "port" => 80}]),
        service("ext", [%{"port" => 80}], type: "ExternalName")
      ],
      slices: []
    }

    {[], diags} = Mapper.workloads(objects)
    codes = diags |> Enum.map(& &1.code) |> Enum.sort()

    assert codes ==
             Enum.sort([
               :k8s_annotation,
               :k8s_annotation,
               :k8s_unsupported,
               :k8s_unsupported,
               :k8s_no_service,
               :k8s_invalid
             ])
  end

  test "a long Ingress name still makes valid route names" do
    name = String.duplicate("very.long-name.", 6)

    objects =
      web_objects(ingresses: [ingress(name, [rule("x.example.com", [path("/", "web", 80)])])])

    {[w | _], []} = Mapper.workloads(objects)
    assert {:ok, [_], []} = Labels.parse(w.labels)
  end

  test "a rule without host and the default backend are catch-alls" do
    ing =
      ingress("any", [%{"http" => %{"paths" => [path("/x", "web", 80, "Exact")]}}])
      |> put_in(["spec", "defaultBackend"], %{
        "service" => %{"name" => "api", "port" => %{"number" => 9000}}
      })

    {ws, []} = Mapper.workloads(web_objects(ingresses: [ing]))
    [web | _] = Enum.filter(ws, &(&1.source == "shop/web"))
    assert web.labels["edge.routes.any-0-0.host"] == "*"
    [api] = Enum.filter(ws, &(&1.source == "shop/api"))
    assert api.labels["edge.routes.any-default.host"] == "*"
    assert api.labels["edge.routes.any-default.path"] == "/"
    assert {:ok, [%{hosts: ["*"]}], []} = Labels.parse(api.labels)

    %{snapshot: snap} = Compiler.compile(ws, edge_network: "k8s")
    assert Enum.all?(snap.routes, &(&1.hosts == ["*"]))
  end

  test "TLS secrets named by our Ingresses, with their hosts" do
    tls = fn ing, entries -> put_in(ing, ["spec", "tls"], entries) end

    ingresses = [
      tls.(ingress("a", []), [%{"hosts" => ["A.example.com"], "secretName" => "s1"}]),
      tls.(ingress("b", []), [
        %{"hosts" => ["b.example.com"], "secretName" => "s1"},
        %{"hosts" => ["c.example.com"]}
      ]),
      tls.(ingress("c", [], class: "nginx"), [
        %{"hosts" => ["d.example.com"], "secretName" => "s2"}
      ])
    ]

    assert Mapper.tls_secrets(ingresses) == [
             %{namespace: "shop", secret: "s1", hosts: ["a.example.com", "b.example.com"]}
           ]
  end
end
