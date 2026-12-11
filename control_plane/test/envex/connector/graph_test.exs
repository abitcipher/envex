defmodule Envex.Connector.GraphTest do
  use ExUnit.Case, async: true

  alias Envex.Connector.Graph

  defp n(id, type, data),
    do: %{"id" => id, "type" => type, "data" => data, "position" => %{"x" => 0, "y" => 0}}

  defp e(s, t), do: %{"id" => "#{s}-#{t}", "source" => s, "target" => t}
  defp doc(nodes, edges), do: %{"nodes" => nodes, "edges" => edges, "viewport" => %{}}
  defp problems(ds), do: for(d <- ds, do: {d.route, d.message})

  test "domain → container is a route for /" do
    {[r], []} =
      Graph.compile(
        doc(
          [
            n("d1", "domain", %{"hosts" => "shop.example.com", "tls" => true}),
            n("c1", "container", %{"container" => "shop-nginx", "port" => 80})
          ],
          [e("d1", "c1")]
        )
      )

    assert r.name == "cx-d1"
    assert r.options == %{"host" => "shop.example.com", "tls" => "true"}
    assert r.targets == [{:container, "shop-nginx", 80}]
    assert r.nodes == ["d1", "c1"]
  end

  test "domain names: one per line, or separated by commas or spaces" do
    {[r], []} =
      Graph.compile(
        doc(
          [
            n("d", "domain", %{"hosts" => " a.test\nb.test, c.test  a.test\n"}),
            n("c", "container", %{"container" => "x"})
          ],
          [e("d", "c")]
        )
      )

    assert r.options["host"] == "a.test,b.test,c.test"
  end

  test "paths, a policy chain, auth, a service fanning out to replicas" do
    nodes = [
      n("d", "domain", %{"hosts" => ["a.test", "www.a.test"]}),
      n("root", "path", %{"value" => "/"}),
      n("api", "path", %{
        "match" => "prefix",
        "value" => "/api",
        "strip_prefix" => true,
        "timeout" => "30s"
      }),
      n("p1", "policy", %{
        "options" => %{"ratelimit" => "10/s", "compress" => true},
        "use" => ["baseline"]
      }),
      n("p2", "policy", %{"options" => %{"ratelimit" => "20/s"}}),
      n("au", "auth", %{"kind" => "signin", "groups" => ["ops", "devs"], "users" => []}),
      n("s", "service", %{"protocol" => "h2c", "healthcheck_path" => "/health"}),
      n("c1", "container", %{"container" => "api-1"}),
      n("c2", "container", %{"container" => "api-2"}),
      n("web", "container", %{"container" => "web"})
    ]

    edges = [
      e("d", "root"),
      e("d", "api"),
      e("root", "web"),
      e("api", "p1"),
      e("p1", "p2"),
      e("p2", "au"),
      e("au", "s"),
      e("s", "c1"),
      e("s", "c2")
    ]

    {routes, []} = Graph.compile(doc(nodes, edges))
    api = Enum.find(routes, &(&1.name == "cx-d-api"))

    assert api.options == %{
             "host" => "a.test,www.a.test",
             "path" => "/api",
             "strip_prefix" => "true",
             "timeout" => "30s",
             "ratelimit" => "20/s",
             "compress" => "true",
             "policies" => "baseline",
             "signin" => "envex",
             "signin.groups" => "ops,devs",
             "protocol" => "h2c",
             "healthcheck.path" => "/health"
           }

    assert api.targets == [{:container, "api-1", nil}, {:container, "api-2", nil}]
    assert Enum.find(routes, &(&1.name == "cx-d-root")).targets == [{:container, "web", nil}]
  end

  test "external backends and basic/forward auth options" do
    nodes = [
      n("d", "domain", %{"hosts" => "x.test"}),
      n("b", "auth", %{"kind" => "basic", "users" => %{"me" => "$2y$05$h"}, "realm" => "x"}),
      n("f", "auth", %{
        "kind" => "forward",
        "url" => "http://authelia:9091/api/authz/forward-auth",
        "response_headers" => ["Remote-User"]
      }),
      n("x", "external", %{"backend" => "https://status.vendor.io"})
    ]

    {[r], []} = Graph.compile(doc(nodes, [e("d", "b"), e("b", "f"), e("f", "x")]))
    assert r.options["basicauth.users.me"] == "$2y$05$h"
    assert r.options["basicauth.realm"] == "x"
    assert r.options["forwardauth.response_headers"] == "Remote-User"
    assert [{:backend, %{host: "status.vendor.io", port: 443, tls: true}}] = r.targets
  end

  test "problems land on the block they concern; other routes still compile" do
    nodes = [
      n("d", "domain", %{"hosts" => "ok.test"}),
      n("c", "container", %{"container" => "web"}),
      n("empty", "domain", %{}),
      n("dangling", "domain", %{"hosts" => "dangling.test"}),
      n("p", "policy", %{}),
      n("nochoice", "container", %{}),
      n("d2", "domain", %{"hosts" => "two.test"}),
      n("s", "service", %{}),
      n("bad", "external", %{"backend" => "nope"}),
      n("d3", "domain", %{"hosts" => "three.test"}),
      n("odd", "mystery", %{})
    ]

    edges = [
      e("d", "c"),
      e("dangling", "p"),
      e("d2", "s"),
      e("d3", "bad"),
      e("c", "d"),
      e("d", "ghost")
    ]

    {routes, ds} = Graph.compile(doc(nodes, edges))
    assert Enum.map(routes, & &1.name) == ["cx-d"]
    ps = problems(ds)

    assert {"empty", "enter a domain"} in ps
    assert {"p", "this route ends here: connect it to a service or a container"} in ps
    assert {"nochoice", "choose a container"} in ps
    assert {"s", "connect this service to at least one container"} in ps
    assert Enum.any?(ps, &match?({"bad", "backend \"nope\"" <> _}, &1))
    assert {"c", "container can't connect to domain"} in ps
    assert {"d", "a connection to a block that no longer exists"} in ps
    assert {"odd", "unknown block \"mystery\""} in ps
  end

  test "loops and ambiguous fan-out are refused" do
    nodes = [
      n("d", "domain", %{"hosts" => "a.test"}),
      n("p1", "policy", %{}),
      n("p2", "policy", %{}),
      n("d2", "domain", %{"hosts" => "b.test"}),
      n("s1", "service", %{}),
      n("s2", "service", %{}),
      n("c", "container", %{"container" => "x"})
    ]

    edges = [
      e("d", "p1"),
      e("p1", "p2"),
      e("p2", "p1"),
      e("d2", "s1"),
      e("d2", "s2"),
      e("s1", "c"),
      e("s2", "c")
    ]

    {[], ds} = Graph.compile(doc(nodes, edges))
    assert {"p1", "a loop"} in problems(ds)
    assert Enum.any?(problems(ds), fn {_, m} -> m =~ "only containers may fan out" end)
  end

  describe "copies (the service's mirror handle)" do
    defp copy(s, t),
      do: Map.put(e(s, t), "sourceHandle", "mirror") |> Map.put("id", "m-#{s}-#{t}")

    test "a service's copies become a host-less route its routes mirror to" do
      {routes, []} =
        Graph.compile(
          doc(
            [
              n("d1", "domain", %{"hosts" => "a.test"}),
              n("d2", "domain", %{"hosts" => "b.test"}),
              n("s1", "service", %{"protocol" => "http", "mirror_percent" => 25}),
              n("c1", "container", %{"container" => "app", "port" => 80}),
              n("c2", "container", %{"container" => "app-next", "port" => 8080})
            ],
            [e("d1", "s1"), e("d2", "s1"), e("s1", "c1"), copy("s1", "c2")]
          )
        )

      by = Map.new(routes, &{&1.name, &1})
      assert Map.keys(by) == ["cx-d1", "cx-d2", "cx-s1-mirror"]
      assert by["cx-d1"].options["mirror"] == "cx-s1-mirror:25"
      assert by["cx-d1"].targets == [{:container, "app", 80}]
      assert by["cx-d2"].options["mirror"] == "cx-s1-mirror:25"
      m = by["cx-s1-mirror"]
      assert m.options == %{"service" => "cx-s1-mirror", "protocol" => "http"}
      assert m.targets == [{:container, "app-next", 8080}]
      assert m.nodes == ["s1", "c2"]
    end

    test "copies only come from a service and go to containers or external servers" do
      {_, ds} =
        Graph.compile(
          doc(
            [
              n("d1", "domain", %{"hosts" => "a.test"}),
              n("s1", "service", %{}),
              n("p1", "path", %{"value" => "/x"}),
              n("c1", "container", %{"container" => "app"})
            ],
            [e("d1", "s1"), e("s1", "c1"), copy("d1", "c1"), copy("s1", "p1")]
          )
        )

      assert {"d1", "only a service sends copies of requests"} in problems(ds)
      assert {"s1", "copies go to a container or an external server, not path"} in problems(ds)
    end
  end

  test "not a document" do
    assert {[], [%{code: :connector_invalid}]} = Graph.compile("x")
  end

  test "a transform block sets and removes headers and query parameters" do
    nodes = [
      n("d", "domain", %{"hosts" => "a.test"}),
      n("t", "transform", %{
        "request_set" => %{"x-client" => "{client_ip}"},
        "query_set" => %{"db" => "db2"},
        "query_remove" => ["debug"],
        "response_remove" => ["server"]
      }),
      n("c", "container", %{"container" => "web"})
    ]

    {[r], []} = Graph.compile(doc(nodes, [e("d", "t"), e("t", "c")]))

    assert Map.take(
             r.options,
             ~w(headers.request.set.x-client query.set.db query.remove headers.response.remove)
           ) == %{
             "headers.request.set.x-client" => "{client_ip}",
             "query.set.db" => "db2",
             "query.remove" => "debug",
             "headers.response.remove" => "server"
           }
  end

  test "a path's method, header and query matches become match.* options" do
    nodes = [
      n("d", "domain", %{"hosts" => "a.test"}),
      n("beta", "path", %{
        "value" => "/",
        "method" => "get",
        "headers" => [
          %{"name" => "X-Env", "value" => "beta"},
          %{"name" => "user-agent", "value" => ".*Mobile.*", "regex" => true},
          %{"name" => " ", "value" => "ignored"}
        ],
        "query" => [%{"name" => "Preview", "value" => "1"}]
      }),
      n("c", "container", %{"container" => "beta-app"})
    ]

    {[r], []} = Graph.compile(doc(nodes, [e("d", "beta"), e("beta", "c")]))

    assert r.options == %{
             "host" => "a.test",
             "path" => "/",
             "match.method" => "GET",
             "match.header.x-env" => "beta",
             "match.header.user-agent.regex" => ".*Mobile.*",
             "match.query.Preview" => "1"
           }
  end

  test "bad matches are problems on the path block" do
    compile = fn data ->
      nodes = [
        n("d", "domain", %{"hosts" => "a.test"}),
        n("p", "path", Map.put(data, "value", "/")),
        n("c", "container", %{"container" => "x"})
      ]

      {_, ds} = Graph.compile(doc(nodes, [e("d", "p"), e("p", "c")]))
      problems(ds)
    end

    assert [{"p", "match.method=" <> _}] = compile.(%{"method" => "FETCH"})

    assert [{"p", msg}] =
             compile.(%{"headers" => [%{"name" => "x", "value" => "(", "regex" => true}]})

    assert msg =~ "not a regular expression"

    assert [{"p", "header x-a is matched twice; keep one row"}] =
             compile.(%{
               "headers" => [
                 %{"name" => "X-A", "value" => "1"},
                 %{"name" => "x-a", "value" => "2"}
               ]
             })

    assert [{"p", "match.header.bad name" <> _}] =
             compile.(%{"headers" => [%{"name" => "bad name", "value" => "1"}]})
  end

  test "a TCP block with names to pass through needs no port" do
    nodes = [
      n("t", "tcp", %{"sni" => ["mail.test", " "], "ipallow" => []}),
      n("c", "container", %{"container" => "mail", "port" => 993})
    ]

    {[r], []} = Graph.compile(doc(nodes, [e("t", "c")]))
    assert r.kind == :tcp
    assert r.options == %{"sni" => "mail.test", "target_port" => "993"}

    {_, ds} = Graph.compile(doc([n("t", "tcp", %{"sni" => []}) | tl(nodes)], [e("t", "c")]))

    assert [{"t", "enter the port Envoy listens on, or names to pass through"}] = problems(ds)
  end

  test "a UDP block forwards its port; the idle timeout is checked" do
    nodes = [
      n("u", "udp", %{"port" => "5353", "ipallow" => ["10.0.0.0/8"], "idle_timeout" => "30s"}),
      n("c", "container", %{"container" => "dns", "port" => 53})
    ]

    {[r], []} = Graph.compile(doc(nodes, [e("u", "c")]))
    assert r.kind == :udp

    assert r.options == %{
             "port" => "5353",
             "ipallow" => "10.0.0.0/8",
             "idle_timeout" => "30s",
             "target_port" => "53"
           }

    bad = [n("u", "udp", %{"port" => "", "sni" => ["x.test"]}) | tl(nodes)]
    {_, ds} = Graph.compile(doc(bad, [e("u", "c")]))
    assert [{"u", "enter the UDP port Envoy listens on"}] = problems(ds)

    slow = [n("u", "udp", %{"port" => "5353", "idle_timeout" => "soon"}) | tl(nodes)]
    {_, ds} = Graph.compile(doc(slow, [e("u", "c")]))
    assert [{"u", "idle timeout: use e.g. 30s, 2m"}] = problems(ds)
  end
end
