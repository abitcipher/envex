defmodule Envex.CompilerPolicyTest do
  use ExUnit.Case, async: true

  alias Envex.{Compiler, Workload}

  defp w(name, labels, opts \\ []) do
    %Workload{
      provider: :docker,
      id: name <> "-id",
      name: name,
      labels: Map.put(labels, "edge.enable", "true"),
      networks: %{"envex_edge" => Keyword.get(opts, :ip, "10.0.0.1")},
      exposed_ports: [80],
      created_at: Keyword.get(opts, :at, ~U[2026-01-01 00:00:00Z]),
      health: :none,
      state: :running
    }
  end

  defp route(result, name), do: Enum.find(result.snapshot.routes, &(&1.name == name))
  defp codes(%{diagnostics: d}), do: Enum.map(d, & &1.code)

  test "named policies merge in order, inline wins; defined on a policy-only container" do
    defs =
      w("policies", %{
        "edge.policy.office.ipallow" => "203.0.113.0/24",
        "edge.policy.office.ratelimit" => "10/s",
        "edge.policy.strict.ratelimit" => "5/s",
        "edge.policy.strict.headers.response.set.X-Frame-Options" => "DENY"
      })

    app =
      w(
        "app",
        %{
          "edge.host" => "app.test",
          "edge.policies" => "office,strict",
          "edge.compress" => "true",
          "edge.headers.response.set.x-frame-options" => "SAMEORIGIN"
        },
        ip: "10.0.0.2"
      )

    r = Compiler.compile([defs, app])
    assert codes(r) == []
    route = route(r, "app")
    p = route.policy
    assert p.ip_allow.cidrs == ["203.0.113.0/24"]
    assert p.rate_limit.requests == 5, "strict comes after office"
    assert p.compress
    assert [%{name: "x-frame-options", value: "SAMEORIGIN"}] = p.response_headers_set
    assert route.origin.attributes["policies"] == "office,strict"
    assert route.origin.attributes["inline_policy"] == "true"

    assert r.policies["office"].status == :ok
    assert r.policies["office"].defined_by == ["policies"]
    assert r.policies["office"].used_by == ["app"]
  end

  test "a route naming a missing or invalid policy is held back, others still work" do
    r =
      Compiler.compile([
        w("bad-def", %{"edge.policy.broken.ipallow" => "not-an-ip"}),
        w("a", %{"edge.host" => "a.test", "edge.policies" => "nope"}, ip: "10.0.0.2"),
        w("b", %{"edge.host" => "b.test", "edge.policies" => "broken"}, ip: "10.0.0.3"),
        w("c", %{"edge.host" => "c.test"}, ip: "10.0.0.4")
      ])

    assert route(r, "a") == nil
    assert route(r, "b") == nil
    assert route(r, "c")
    assert Enum.count(codes(r), &(&1 == :policy_unresolved)) == 2
    assert :invalid_policy in codes(r)
    assert r.policies["nope"].status == :missing
    assert r.policies["broken"].status == :invalid
    # the service itself still exists (endpoints known), only the route is held
    assert Enum.any?(r.snapshot.services, &(&1.name == "a"))
  end

  test "different definitions of one name conflict; identical ones (replicas) don't" do
    same = %{"edge.policy.p.ratelimit" => "10/s"}
    ok = Compiler.compile([w("x", same), w("y", same, ip: "10.0.0.2")])
    assert ok.policies["p"].status == :ok

    clash =
      Compiler.compile([
        w("x", same),
        w("y", %{"edge.policy.p.ratelimit" => "99/s"}, ip: "10.0.0.2"),
        w("app", %{"edge.host" => "app.test", "edge.policies" => "p"}, ip: "10.0.0.3")
      ])

    assert clash.policies["p"].status == :conflict
    assert :policy_conflict in codes(clash)
    assert route(clash, "app") == nil
  end

  test "invalid inline options make the route invalid; policy timeout fills the route's" do
    r =
      Compiler.compile([
        w("a", %{"edge.host" => "a.test", "edge.ratelimit" => "lots"}),
        w("b", %{"edge.host" => "b.test", "edge.timeout" => "30s"}, ip: "10.0.0.2")
      ])

    assert route(r, "a") == nil
    assert :invalid_label in codes(r)
    assert route(r, "b").timeout_ms == 30_000
    assert route(r, "b").policy == nil, "a timeout alone needs no RoutePolicy"
  end

  describe "console views" do
    alias Envex.Console

    setup do
      r =
        Compiler.compile([
          w("defs", %{
            "edge.policy.office.ipallow" => "203.0.113.0/24",
            "edge.policy.office.headers.response.set.x-frame-options" => "DENY"
          }),
          w(
            "app",
            %{"edge.host" => "app.test", "edge.policies" => "office", "edge.ratelimit" => "5/s"},
            ip: "10.0.0.2"
          ),
          w("held", %{"edge.host" => "held.test", "edge.policies" => "ghost"}, ip: "10.0.0.3")
        ])

      %{state: %{plan: %{snapshot: r.snapshot, diagnostics: r.diagnostics, policies: r.policies}}}
    end

    test "routes carry their policies and the effective summary", %{state: state} do
      [app] = Console.routes(state)
      assert app.policy.names == ["office"]
      assert app.policy.inline

      assert app.policy.summary == [
               "IP allow-list (1)",
               "rate limit 5/s",
               "response headers (1)"
             ]
    end

    test "policies list definitions, users and problems", %{state: state} do
      %{named: named, problems: problems} = Console.policies(state)
      assert Enum.map(named, &{&1.name, &1.status}) == [{"ghost", :missing}, {"office", :ok}]
      office = Enum.find(named, &(&1.name == "office"))
      assert {"IP allow-list", "203.0.113.0/24"} in office.details
      assert office.used_by == ["app"]
      assert [%{code: :policy_unresolved, route: _}] = problems
    end
  end

  describe "basic auth" do
    alias Envex.{Console, Policy}

    @bcrypt "$2b$10$" <> String.duplicate("A", 53)
    @argon "$argon2id$v=19$m=19456,t=2,p=1$c29tZXNhbHRzb21lc2FsdA$" <> String.duplicate("B", 43)

    test "users from named policies and inline add up; realm later wins" do
      r =
        Compiler.compile([
          w("defs", %{
            "edge.policy.staff.basicauth.users.alice" => @bcrypt,
            "edge.policy.staff.basicauth.realm" => "Staff"
          }),
          w(
            "app",
            %{
              "edge.host" => "app.test",
              "edge.policies" => "staff",
              "edge.basicauth.users.Bob" => @argon
            },
            ip: "10.0.0.2"
          )
        ])

      assert codes(r) == []
      auth = route(r, "app").policy.basic_auth
      assert auth.realm == "Staff"
      assert Enum.map(auth.users, & &1.name) == ["Bob", "alice"], "names keep their case"
    end

    test "weak or plain values are refused and hold the route back" do
      for bad <- ["{SHA}W6ph5Mm5Pz8GgiULbPgzG37mj9g=", "$apr1$abc$def", "hunter2"] do
        assert {:error, [msg]} = Policy.parse(%{"basicauth.users.alice" => bad})
        assert msg =~ "alice"
      end

      assert {:error, [_]} = Policy.parse(%{"basicauth.users.al ice" => @bcrypt})
      assert {:error, [_]} = Policy.parse(%{"basicauth.realm" => "x"})

      r = Compiler.compile([w("a", %{"edge.host" => "a.test", "edge.basicauth.users.x" => "pw"})])
      assert route(r, "a") == nil
    end

    test "hashes never reach the API JSON or the inspector" do
      r =
        Compiler.compile([
          w("a", %{"edge.host" => "a.test", "edge.basicauth.users.alice" => @bcrypt})
        ])

      state = %{plan: %{snapshot: r.snapshot, diagnostics: r.diagnostics, policies: r.policies}}
      json = Jason.encode!(%{routes: Console.routes(state)})
      assert json =~ "alice"
      refute json =~ "$2b$"
      refute Console.ir_json(r.snapshot) =~ "$2b$"
      assert Console.ir_json(r.snapshot) =~ "(hidden)"
      assert [%{policy: %{summary: ["basic auth (1 user)"]}}] = Console.routes(state)
    end
  end

  describe "forward auth" do
    alias Envex.Policy

    test "named policy with a URL; inline replaces it whole" do
      r =
        Compiler.compile([
          w("defs", %{
            "edge.policy.sso.forwardauth.url" => "http://authelia:9091/api/authz/forward-auth",
            "edge.policy.sso.forwardauth.response_headers" => "Remote-User, Remote-Groups"
          }),
          w("a", %{"edge.host" => "a.test", "edge.policies" => "sso"}, ip: "10.0.0.2"),
          w(
            "b",
            %{
              "edge.host" => "b.test",
              "edge.policies" => "sso",
              "edge.forwardauth.url" => "https://auth.example.com/check",
              "edge.forwardauth.timeout" => "2s"
            },
            ip: "10.0.0.3"
          )
        ])

      assert codes(r) == []
      a = route(r, "a").policy.forward_auth
      assert a.url == "http://authelia:9091/api/authz/forward-auth"
      assert a.response_headers == ["remote-user", "remote-groups"]
      assert a.timeout_ms == 0
      b = route(r, "b").policy.forward_auth

      assert {b.url, b.response_headers, b.timeout_ms} ==
               {"https://auth.example.com/check", [], 2000}
    end

    test "bad URLs and lone options are refused" do
      for bad <- ["ftp://x/y", "http://user:pw@auth/check", "authelia:9091", "http://a b/"] do
        assert {:error, [_]} = Policy.parse(%{"forwardauth.url" => bad}), bad
      end

      assert {:error, [msg]} = Policy.parse(%{"forwardauth.response_headers" => "remote-user"})
      assert msg =~ "needs forwardauth.url"
      assert {:error, [_]} = Policy.parse(%{"forwardauth.nope" => "x"})
    end

    test "summary names the auth service" do
      {:ok, p} = Policy.parse(%{"forwardauth.url" => "http://authelia:9091/x"})
      assert Policy.summary(p) == ["forward auth (authelia:9091)"]
    end
  end

  describe "envex sign-in" do
    test "signin=envex becomes forward auth to the control plane; not with forwardauth" do
      r =
        Compiler.compile([
          w("a", %{"edge.host" => "a.test", "edge.signin" => "envex"}, ip: "10.0.0.2"),
          w(
            "b",
            %{
              "edge.host" => "b.test",
              "edge.signin" => "envex",
              "edge.forwardauth.url" => "http://authelia:9091/x"
            },
            ip: "10.0.0.3"
          ),
          w("c", %{"edge.host" => "c.test", "edge.signin" => "github"}, ip: "10.0.0.4")
        ])

      fa = route(r, "a").policy.forward_auth
      assert fa.url == Envex.SignIn.check_url()
      assert fa.response_headers == ["remote-user", "remote-groups"]
      assert route(r, "b") == nil
      assert route(r, "c") == nil
      assert Enum.sort(codes(r)) == [:invalid_label, :policy_unresolved]

      eff = Envex.Console.route_policy(route(r, "a")).effective
      assert eff.signin == :envex and eff.forward_auth == nil
      assert Envex.Policy.summary(eff) == ["envex sign-in"]
    end

    test "signin.groups / signin.users limit a route; they travel in its check URL" do
      r =
        Compiler.compile([
          w(
            "a",
            %{
              "edge.host" => "a.test",
              "edge.signin" => "envex",
              "edge.signin.groups" => "ops, envex admins ,ops",
              "edge.signin.users" => "alice"
            },
            ip: "10.0.0.2"
          ),
          w("b", %{"edge.host" => "b.test", "edge.signin.groups" => "ops"}, ip: "10.0.0.3"),
          w(
            "c",
            %{"edge.host" => "c.test", "edge.signin" => "envex", "edge.signin.users" => " , "},
            ip: "10.0.0.4"
          )
        ])

      url = route(r, "a").policy.forward_auth.url
      assert url == Envex.SignIn.check_url() <> "?groups=ops%2Cenvex+admins&users=alice"
      assert route(r, "b") == nil, "groups without signin=envex"
      assert route(r, "c") == nil, "an empty list"

      details = Envex.Policy.details(Envex.Console.route_policy(route(r, "a")).effective)

      assert {"Sign-in", "envex console account\ngroups ops, envex admins\nusers alice"} in details
    end
  end

  describe "backend TLS (containers)" do
    test "backend.tls with a server name or insecure; anything else is refused" do
      r =
        Compiler.compile([
          w(
            "a",
            %{
              "edge.host" => "a.test",
              "edge.backend.tls" => "true",
              "edge.backend.tls.servername" => "Portainer.LAN"
            },
            ip: "10.0.0.2"
          ),
          w(
            "b",
            %{
              "edge.host" => "b.test",
              "edge.backend.tls" => "true",
              "edge.backend.tls.insecure" => "true",
              "edge.protocol" => "grpc"
            },
            ip: "10.0.0.3"
          ),
          w("c", %{"edge.host" => "c.test", "edge.backend.tls" => "true"}, ip: "10.0.0.4"),
          w("d", %{"edge.host" => "d.test", "edge.backend.tls.servername" => "x.lan"},
            ip: "10.0.0.5"
          ),
          w(
            "e",
            %{
              "edge.host" => "e.test",
              "edge.backend.tls" => "true",
              "edge.backend.tls.insecure" => "true",
              "edge.protocol" => "h2c"
            },
            ip: "10.0.0.6"
          )
        ])

      tls = fn name -> Enum.find(r.snapshot.services, &(&1.name == name)).upstream_tls end
      assert tls.("a") == %Envex.Control.V1alpha1.UpstreamTls{sni: "portainer.lan"}
      assert tls.("b") == %Envex.Control.V1alpha1.UpstreamTls{insecure: true}
      assert Enum.map(r.snapshot.services, & &1.name) == ["a", "b"]

      msgs = for d <- r.diagnostics, do: {d.workload, d.message}

      assert {"c", "backend.tls needs backend.tls.servername" <> _} =
               Enum.find(msgs, &(elem(&1, 0) == "c"))

      assert {"d", "backend.tls.servername and backend.tls.insecure need backend.tls=true"} in msgs

      assert {"e", "protocol=h2c is cleartext" <> _} = Enum.find(msgs, &(elem(&1, 0) == "e"))
    end
  end

  describe "path rewrite" do
    test "backend.path replaces the matched path; refused with regex paths or strip_prefix" do
      r =
        Compiler.compile([
          w(
            "a",
            %{
              "edge.host" => "a.test",
              "edge.path" => "/anower",
              "edge.backend.path" => "/route123"
            },
            ip: "10.0.0.2"
          ),
          w(
            "b",
            %{"edge.host" => "b.test", "edge.path.regex" => "^/x.*", "edge.backend.path" => "/y"},
            ip: "10.0.0.3"
          ),
          w(
            "c",
            %{
              "edge.host" => "c.test",
              "edge.path" => "/c",
              "edge.strip_prefix" => "true",
              "edge.backend.path" => "/"
            },
            ip: "10.0.0.4"
          ),
          w("d", %{"edge.host" => "d.test", "edge.backend.path" => "no-slash"}, ip: "10.0.0.5")
        ])

      assert route(r, "a").path_rewrite == "/route123"
      assert Enum.map(r.snapshot.routes, & &1.name) == ["a"]

      msgs = Map.new(r.diagnostics, &{&1.workload, &1.message})
      assert msgs["b"] =~ "needs a prefix or exact path"
      assert msgs["c"] =~ "strip_prefix=true is backend.path=/"
      assert msgs["d"] =~ "an absolute path"
    end

    test "a Connector Path block's rewrite becomes backend.path" do
      doc = %{
        "nodes" => [
          %{"id" => "d", "type" => "domain", "data" => %{"hosts" => "domain3.test"}},
          %{
            "id" => "p",
            "type" => "path",
            "data" => %{"value" => "/anower", "rewrite" => "/route123"}
          },
          %{
            "id" => "x",
            "type" => "external",
            "data" => %{"backend" => "https://domain11.example"}
          }
        ],
        "edges" => [%{"source" => "d", "target" => "p"}, %{"source" => "p", "target" => "x"}]
      }

      {[route], []} = Envex.Connector.Graph.compile(doc)
      assert route.options["backend.path"] == "/route123"
    end
  end

  describe "redirects" do
    test "a redirect route answers by itself: no service, no address needed" do
      r =
        Compiler.compile([
          # A container on no network at all can still redirect.
          %Envex.Workload{
            provider: :docker,
            id: "www-id",
            name: "www",
            labels: %{
              "edge.enable" => "true",
              "edge.host" => "www.example.test",
              "edge.redirect" => "https://example.test"
            }
          },
          w(
            "moved",
            %{
              "edge.host" => "old.test",
              "edge.path" => "/docs",
              "edge.redirect" => "https://new.test:8443/manual",
              "edge.redirect.code" => "302"
            },
            ip: "10.0.0.3"
          ),
          w(
            "bad",
            %{
              "edge.host" => "bad.test",
              "edge.redirect" => "https://x.test",
              "edge.backend.path" => "/y"
            },
            ip: "10.0.0.4"
          ),
          w("badurl", %{"edge.host" => "u.test", "edge.redirect" => "example.test"},
            ip: "10.0.0.5"
          ),
          w("code", %{"edge.host" => "c.test", "edge.redirect.code" => "301"}, ip: "10.0.0.6")
        ])

      www = route(r, "www")
      assert www.service == ""

      assert www.redirect == %Envex.Control.V1alpha1.Redirect{
               scheme: "https",
               host: "example.test",
               port: 0,
               path: "",
               code: 308
             }

      assert route(r, "moved").redirect == %Envex.Control.V1alpha1.Redirect{
               scheme: "https",
               host: "new.test",
               port: 8443,
               path: "/manual",
               code: 302
             }

      assert r.snapshot.services == []

      msgs = Map.new(r.diagnostics, &{&1.workload, &1.message})
      assert msgs["bad"] =~ "doesn't forward"
      assert msgs["badurl"] =~ "a URL like"
      assert msgs["code"] =~ "redirect.code needs redirect"
    end

    test "route files and the Connector: a redirect needs no backend" do
      {routes, policies, []} =
        Envex.Providers.File.Parser.parse([
          {"r.yaml",
           "routes:\n  www: {host: www.f.test, redirect: \"https://f.test\", redirect.code: 301}\n"}
        ])

      r = Compiler.compile(Envex.Providers.File.Parser.workloads(routes, policies, %{}))
      assert %{redirect: %{host: "f.test", code: 301}, service: ""} = route(r, "www")

      doc = %{
        "nodes" => [
          %{"id" => "d", "type" => "domain", "data" => %{"hosts" => "www.c.test"}},
          %{
            "id" => "rd",
            "type" => "redirect",
            "data" => %{"url" => "https://c.test", "code" => "308"}
          }
        ],
        "edges" => [%{"source" => "d", "target" => "rd"}]
      }

      {[cx], []} = Envex.Connector.Graph.compile(doc)
      assert cx.options["redirect"] == "https://c.test"
      assert cx.targets == []
      assert cx.nodes == ["d", "rd"]
    end
  end

  describe "request transforms" do
    test "variables become Envoy commands; a literal % no longer breaks Envoy; query parameters" do
      r =
        Compiler.compile([
          w(
            "a",
            %{
              "edge.host" => "a.test",
              "edge.headers.request.set.x-client" => "{client_ip}",
              "edge.headers.request.set.x-db" => "{query:db}",
              "edge.headers.response.set.x-note" => "100%",
              "edge.query.set.db" => "{header:x-db}",
              "edge.query.remove" => "debug, trace"
            },
            ip: "10.0.0.2"
          ),
          w("bad", %{"edge.host" => "b.test", "edge.headers.request.set.x" => "{secret}"},
            ip: "10.0.0.3"
          ),
          w("badq", %{"edge.host" => "c.test", "edge.query.set.a&b" => "x"}, ip: "10.0.0.4")
        ])

      p = route(r, "a").policy
      vals = fn hs -> Map.new(hs, &{&1.name, &1.value}) end

      assert vals.(p.request_headers_set) == %{
               "x-client" => "%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT%",
               "x-db" => "%QUERY_PARAM(db)%"
             }

      assert vals.(p.response_headers_set) == %{"x-note" => "100%%"}
      assert vals.(p.query_set) == %{"db" => "%REQ(x-db)%"}
      assert p.query_remove == ["debug", "trace"]

      # The console shows what was written.
      eff = Envex.Console.route_policy(route(r, "a")).effective
      assert eff.response_set == %{"x-note" => "100%"}
      assert eff.query_set == %{"db" => "{header:x-db}"}

      msgs = Map.new(r.diagnostics, &{&1.workload, &1.message})
      assert msgs["bad"] =~ "unknown variable {secret}"
      assert msgs["badq"] =~ "query parameter names"
    end
  end

  describe "tcp routes" do
    test "labels: replicas share a service; published ports need an allow-list; ports are never shared" do
      opts = [tcp_public: [{15432, 15440}], entrypoints: [%{name: "web", port: 8080}]]

      ws = [
        w(
          "db-1",
          %{
            "edge.tcp.pg.port" => "15432",
            "edge.tcp.pg.target_port" => "5432",
            "edge.tcp.pg.ipallow" => "203.0.113.0/24"
          },
          ip: "10.0.0.2"
        ),
        %{
          w(
            "db-2",
            %{
              "edge.tcp.pg.port" => "15432",
              "edge.tcp.pg.target_port" => "5432",
              "edge.tcp.pg.ipallow" => "203.0.113.0/24"
            },
            ip: "10.0.0.3"
          )
          | group_hint: "db-1"
        },
        w("mysql", %{"edge.tcp.my.port" => "3307", "edge.tcp.my.target_port" => "3306"},
          ip: "10.0.0.4"
        ),
        w("open", %{"edge.tcp.x.port" => "15433", "edge.tcp.x.target_port" => "1"},
          ip: "10.0.0.5"
        ),
        w("clash", %{"edge.tcp.y.port" => "3307", "edge.tcp.y.target_port" => "1"},
          ip: "10.0.0.6",
          at: ~U[2026-02-01 00:00:00Z]
        ),
        w("admin", %{"edge.tcp.z.port" => "9901", "edge.tcp.z.target_port" => "1"},
          ip: "10.0.0.7"
        ),
        w("bad", %{"edge.tcp.b.port" => "0"}, ip: "10.0.0.8")
      ]

      r = Compiler.compile(ws, opts)
      routes = Map.new(r.snapshot.tcp_routes, &{&1.name, &1})

      assert %{port: 15432, public: true, ip_allow: ["203.0.113.0/24"]} = routes["db-1-tcp-pg"]
      assert %{port: 3307, public: false} = routes["mysql-tcp-my"]
      assert map_size(routes) == 2

      pg = Enum.find(r.snapshot.services, &(&1.name == "db-1-tcp-pg"))

      assert Enum.map(pg.endpoints, &{&1.address, &1.port}) == [
               {"10.0.0.2", 5432},
               {"10.0.0.3", 5432}
             ]

      msgs = Map.new(r.diagnostics, &{&1.workload, &1.message})
      assert msgs["open"] =~ "is published (ENVEX_TCP_PORTS): set tcp.x.ipallow"
      assert msgs["clash"] =~ "port 3307 is already in use"
      assert msgs["admin"] =~ "port 9901 is already in use"
      assert msgs["bad"] =~ "port must be a port"
    end

    test "udp: one route per UDP port, separate from TCP ports; published ones need an allow-list" do
      opts = [udp_public: [{5353, 5353}, {27015, 27020}]]

      ws = [
        w(
          "dns",
          %{
            "edge.udp.dns.port" => "5353",
            "edge.udp.dns.target_port" => "53",
            "edge.udp.dns.ipallow" => "203.0.113.0/24",
            "edge.udp.dns.idle_timeout" => "30s",
            # The same number over TCP is another route.
            "edge.tcp.dns.port" => "5353",
            "edge.tcp.dns.target_port" => "53"
          },
          ip: "10.0.0.2"
        ),
        w("game", %{"edge.udp.g.port" => "27015"}, ip: "10.0.0.3"),
        w("wg", %{"edge.udp.wg.port" => "51820", "edge.udp.wg.target_port" => "51820"},
          ip: "10.0.0.4"
        ),
        w("clash", %{"edge.udp.c.port" => "5353", "edge.udp.c.ipallow" => "10.0.0.0/8"},
          ip: "10.0.0.5",
          at: ~U[2026-02-01 00:00:00Z]
        ),
        w("syslog", %{"edge.udp.log.port" => "5514", "edge.udp.log.target_port" => "514"},
          ip: "10.0.0.6"
        ),
        w("bad", %{"edge.udp.b.port" => "5515", "edge.udp.b.sni" => "x.test"}, ip: "10.0.0.7")
      ]

      r = Compiler.compile(ws, opts)
      udp = Map.new(r.snapshot.udp_routes, &{&1.name, &1})

      assert %{port: 5353, public: true, ip_allow: ["203.0.113.0/24"], idle_timeout_ms: 30_000} =
               udp["dns-udp-dns"]

      assert %{port: 5514, public: false, idle_timeout_ms: 0} = udp["syslog-udp-log"]
      # An unknown key is only a warning.
      assert %{port: 5515} = udp["bad-udp-b"]
      assert map_size(udp) == 3
      assert [%{port: 5353}] = r.snapshot.tcp_routes

      assert [%{address: "10.0.0.2", port: 53}] =
               Enum.find(r.snapshot.services, &(&1.name == "dns-udp-dns")).endpoints

      msgs = Map.new(r.diagnostics, &{&1.workload, &1.message})
      assert msgs["game"] =~ "is published (ENVEX_UDP_PORTS): set udp.g.ipallow"
      assert msgs["wg"] =~ "UDP port 51820 is already in use"
      assert msgs["clash"] =~ "UDP port 5353 is already in use"
      assert msgs["bad"] =~ ~s(unknown label "edge.udp.b.sni")
    end

    test "a container with only UDP routes is fine" do
      r = Compiler.compile([w("dns", %{"edge.udp.dns.port" => "5353"}, ip: "10.0.0.2")])
      refute Enum.any?(r.diagnostics, &(&1.code == :no_routes))
      assert [%{port: 5353, service: "dns-udp-dns"}] = r.snapshot.udp_routes
    end

    test "a container with only TCP routes is fine" do
      r = Compiler.compile([w("db", %{"edge.tcp.pg.port" => "5433"}, ip: "10.0.0.2")])
      refute Enum.any?(r.diagnostics, &(&1.code == :no_routes))
      assert [%{port: 5433}] = r.snapshot.tcp_routes
    end

    test "TLS passthrough: by SNI on the HTTPS port, shared ports, never a name envex serves" do
      opts = [
        tcp_public: [{9443, 9443}],
        entrypoints: [
          %{name: "web", port: 8080},
          %{name: "websecure", port: 8443, protocol: :https}
        ]
      ]

      ws = [
        w("shop", %{"edge.host" => "shop.test", "edge.tls" => "true"}, ip: "10.0.0.1"),
        w("mail", %{"edge.tcp.mail.sni" => "Mail.test, *.mail.test"},
          ip: "10.0.0.2",
          at: ~U[2025-01-01 00:00:00Z]
        ),
        w(
          "pg",
          %{
            "edge.tcp.pg.sni" => "db.test",
            "edge.tcp.pg.port" => "9443",
            "edge.tcp.pg.ipallow" => "10.0.0.0/8"
          },
          ip: "10.0.0.3"
        ),
        w("pg2", %{"edge.tcp.pg.sni" => "db2.test", "edge.tcp.pg.port" => "9443"},
          ip: "10.0.0.4"
        ),
        w("clash", %{"edge.tcp.c.sni" => "mail.test"}, ip: "10.0.0.5"),
        w("shop-raw", %{"edge.tcp.s.sni" => "shop.test"}, ip: "10.0.0.6"),
        w("bare", %{"edge.tcp.b.port" => "8443"}, ip: "10.0.0.7"),
        w("star", %{"edge.tcp.st.sni" => "*"}, ip: "10.0.0.8")
      ]

      r = Compiler.compile(ws, opts)
      routes = Map.new(r.snapshot.tcp_routes, &{&1.name, &1})

      assert %{port: 8443, public: false, sni_hosts: ["*.mail.test", "mail.test"]} =
               routes["mail-tcp-mail"]

      assert %{port: 9443, public: true, sni_hosts: ["db.test"]} = routes["pg-tcp-pg"]
      assert map_size(routes) == 2

      msgs = Map.new(r.diagnostics, &{&1.workload, &1.message})
      assert msgs["pg2"] =~ "is published (ENVEX_TCP_PORTS): set tcp.pg.ipallow"
      assert msgs["clash"] =~ "mail.test is already passed through on port 8443"
      assert msgs["shop-raw"] =~ "shop.test is served over HTTPS by envex"
      assert msgs["bare"] =~ "port 8443 is envex's HTTPS port: set tcp.b.sni"
      assert msgs["star"] =~ "is not a host name"

      no_https = Compiler.compile([w("mail", %{"edge.tcp.mail.sni" => "mail.test"})])
      assert [] = no_https.snapshot.tcp_routes
      assert [%{message: msg}] = Enum.filter(no_https.diagnostics, &(&1.workload == "mail"))
      assert msg =~ "needs the HTTPS entrypoint"
    end
  end
end
