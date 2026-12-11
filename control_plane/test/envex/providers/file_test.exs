defmodule Envex.Providers.FileTest do
  use ExUnit.Case, async: false

  alias Envex.{Compiler, Store}
  alias Envex.Providers.File, as: FileProvider
  alias Envex.Providers.File.Parser

  @yaml """
  routes:
    nas:
      host: nas.example.com
      backends:
        - 192.168.1.10:5000
        - http://192.168.1.11:5000/
      tls: true
      policies: [baseline]
      basicauth:
        users:
          me: "$2y$05$abcdefghijklmnopqrstuuJ7bVf3wP0u8Zl0Vf1wMS3iM6R2iXq9e"
    photos:
      host: [photos.example.com, img.example.com]
      path: /api
      backends: immich.lan:2283
  policies:
    baseline:
      headers.response.set.x-frame-options: DENY
      compress: true
  """

  defp compile(files, addresses \\ %{}) do
    {routes, policies, diags} = Parser.parse(files)
    r = Compiler.compile(Parser.workloads(routes, policies, addresses))
    {r, diags}
  end

  defp route(r, name), do: Enum.find(r.snapshot.routes, &(&1.name == name))
  defp service(r, name), do: Enum.find(r.snapshot.services, &(&1.name == name))

  describe "Parser → Compiler" do
    test "mirror: copies to a route without a host, which is a service only" do
      yaml = """
      routes:
        app:
          host: app.test
          backends: 10.0.0.2:80
          mirror: [next]
          mirror.percent: 20
        next:
          backends: 10.0.0.3:80
      """

      {r, []} = compile([{"a.yaml", yaml}])
      assert r.diagnostics == []
      assert Enum.map(r.snapshot.routes, & &1.name) == ["app"]
      assert [%{service: "next", percent: 20}] = route(r, "app").mirrors
      assert [%{address: "10.0.0.3"}] = service(r, "next").endpoints
    end

    test "file routes compile like containers: replicas, policies, nested options" do
      {r, []} = compile([{"a.yaml", @yaml}], %{"immich.lan" => ["10.1.2.3"]})
      assert Enum.map(r.diagnostics, & &1.code) == [:certificate_pending]

      nas = service(r, "nas")

      assert Enum.map(nas.endpoints, &{&1.address, &1.port}) == [
               {"192.168.1.10", 5000},
               {"192.168.1.11", 5000}
             ]

      p = route(r, "nas").policy
      assert p.basic_auth.users |> Enum.map(& &1.name) == ["me"]
      assert Enum.any?(p.response_headers_set, &(&1.name == "x-frame-options"))
      assert p.compress

      photos = route(r, "photos")
      assert photos.hosts == ["photos.example.com", "img.example.com"]
      assert {:prefix, "/api"} = photos.path.kind
      assert [%{address: "10.1.2.3", port: 2283}] = service(r, "photos").endpoints
    end

    test "an unresolved host name adds no backend" do
      {r, []} = compile([{"a.yaml", @yaml}])
      refute route(r, "photos")
      assert route(r, "nas")
    end

    test "broken files, routes and backends are diagnostics; the rest still works" do
      files = [
        {"bad.yaml", "routes: [unclosed"},
        {"list.yaml", "- a\n- b\n"},
        {"unreadable.yaml", {:error, "cannot read: permission denied"}},
        {"x.yaml",
         """
         extra: 1
         routes:
           Bad_Name: {host: a.test, backends: [1.2.3.4:80]}
           noback: {host: a.test}
           mixed: {host: b.test, backends: ["http://1.2.3.4:80", "https://b.lan"]}
           portless: {host: c.test, backends: [c.lan]}
           reserved: {host: d.test, port: 80, backends: [1.2.3.4:80]}
           nested: {host: e.test, backends: [1.2.3.4:80], headers: [{a: b}]}
           ok: {host: ok.test, backends: [1.2.3.4:80]}
         """},
        {"y.yaml", "routes:\n  ok: {host: other.test, backends: [5.6.7.8:80]}\n"}
      ]

      {r, diags} = compile(files)
      assert Enum.all?(diags, &(&1.code == :file_invalid and &1.level == :error))

      msgs = Enum.map(diags, &{&1.workload, &1.route, &1.message})
      assert Enum.any?(msgs, &match?({"file bad.yaml", nil, "not valid YAML" <> _}, &1))
      assert {"file list.yaml", nil, "expected a map with routes: and policies:"} in msgs
      assert {"file unreadable.yaml", nil, "cannot read: permission denied"} in msgs

      assert Enum.any?(
               msgs,
               &match?({"file x.yaml", nil, "unknown top-level key \"extra\"" <> _}, &1)
             )

      for {name, text} <- [
            {"Bad_Name", "lowercase"},
            {"noback", "backends: required"},
            {"mixed", "not both"},
            {"portless", "host:port"},
            {"reserved", "port: not used"},
            {"nested", "headers: expected"},
            {"ok", "already defined in x.yaml"}
          ] do
        assert Enum.any?(msgs, fn {_, r, m} -> r == name and m =~ text end), "#{name}: #{text}"
      end

      assert [%{hosts: ["ok.test"]}] = r.snapshot.routes
    end

    test "https backends: verified against the host name, or explicitly not" do
      yaml = """
      routes:
        ext: {host: ext.test, backends: ["https://api.example.org"]}
        self: {host: self.test, backends: ["https://10.0.0.9:8443"], backend.tls.insecure: true}
        named: {host: named.test, backends: ["https://10.0.0.9:8443"], backend: {tls: {servername: nas.lan}}}
        bare: {host: bare.test, backends: ["https://10.0.0.9:8443"]}
      """

      {r, []} = compile([{"a.yaml", yaml}], %{"api.example.org" => ["93.184.215.14"]})

      assert service(r, "ext").upstream_tls == %Envex.Control.V1alpha1.UpstreamTls{
               sni: "api.example.org"
             }

      assert [%{port: 443}] = service(r, "ext").endpoints

      assert service(r, "self").upstream_tls == %Envex.Control.V1alpha1.UpstreamTls{
               sni: "",
               insecure: true
             }

      assert service(r, "named").upstream_tls.sni == "nas.lan"
      refute service(r, "bare")
      assert [%{code: :invalid_label, message: "backend.tls needs" <> _}] = r.diagnostics
    end

    test "container: routes to containers by name, live, like a Connector block" do
      yaml = """
      routes:
        shop:
          host: shop.test
          container: shop-web
          port: 8080
        both:
          host: both.test
          container: [api-1, api-2]
        bad: {host: bad.test, container: [1, 2]}
        net: {host: net.test, container: x, network: other}
      """

      {routes, policies, diags} = Parser.parse([{"a.yaml", yaml}])
      assert Enum.map(diags, & &1.route) |> Enum.sort() == ["bad", "net"]

      docker = fn name, ip, ports ->
        %Envex.Workload{
          provider: :docker,
          id: name <> "-0123456789",
          name: name,
          networks: %{"envex_edge" => ip},
          exposed_ports: ports
        }
      end

      ws =
        Parser.workloads(routes, policies, %{}) ++
          [
            docker.("shop-web", "10.0.0.2", [80, 8080]),
            docker.("api-1", "10.0.0.3", [80]),
            docker.("api-2", "10.0.0.4", [80])
          ]

      {expanded, []} = Envex.Targets.expand(ws)
      r = Compiler.compile(expanded)

      # shop-web exposes two ports: port: picks one, as edge.port does.
      assert [%{address: "10.0.0.2", port: 8080}] = service(r, "shop").endpoints
      assert Enum.map(service(r, "both").endpoints, & &1.address) == ["10.0.0.3", "10.0.0.4"]
    end

    test "tcp: routes to another server's database or to a container" do
      yaml = """
      tcp:
        mysql2:
          port: 3307
          backends: ["https://vps3.example.org:3306"]
          ipallow: 10.0.0.0/8
        cache:
          port: 6380
          container: redis
          target_port: 6379
        bad: {port: 6390, container: x, path: /nope}
      """

      {routes, policies, diags} = Parser.parse([{"t.yaml", yaml}])
      assert [%{route: "bad", message: "bad: path: not a tcp option" <> _}] = diags

      redis = %Envex.Workload{
        provider: :docker,
        id: "redis-0123456789",
        name: "redis",
        networks: %{"envex_edge" => "10.0.0.9"},
        exposed_ports: [6379]
      }

      ws =
        Parser.workloads(routes, policies, %{"vps3.example.org" => ["198.51.100.7"]}) ++ [redis]

      {expanded, []} = Envex.Targets.expand(ws)
      r = Compiler.compile(expanded)

      tcp = Map.new(r.snapshot.tcp_routes, &{&1.name, &1})
      assert %{port: 3307, ip_allow: ["10.0.0.0/8"], public: false} = tcp["tcp-mysql2"]
      assert %{port: 6380} = tcp["tcp-cache"]

      my = service(r, "tcp-mysql2")
      assert [%{address: "198.51.100.7", port: 3306}] = my.endpoints
      assert my.upstream_tls.sni == "vps3.example.org"
      assert [%{address: "10.0.0.9", port: 6379}] = service(r, "tcp-cache").endpoints
    end

    test "udp: routes to a DNS server elsewhere or to a container" do
      yaml = """
      udp:
        dns:
          port: 5353
          backends: ["ns1.example.org:53"]
          ipallow: 10.0.0.0/8
          idle_timeout: 10s
        game:
          port: 27015
          container: game
        tls: {port: 5354, backends: ["https://x.example.org"]}
        noport: {backends: ["1.2.3.4:53"]}
        bad: {port: 6390, container: x, sni: x.test}
      """

      {routes, policies, diags} = Parser.parse([{"u.yaml", yaml}])

      assert [
               %{route: "bad", message: "bad: sni: not a udp option" <> _},
               %{route: "noport", message: "noport: port: required" <> _},
               %{route: "tls", message: "tls: backends: UDP backends are host:port" <> _}
             ] = Enum.sort_by(diags, & &1.route)

      game = %Envex.Workload{
        provider: :docker,
        id: "game-0123456789",
        name: "game",
        networks: %{"envex_edge" => "10.0.0.9"},
        exposed_ports: [27015]
      }

      ws = Parser.workloads(routes, policies, %{"ns1.example.org" => ["198.51.100.53"]}) ++ [game]
      {expanded, []} = Envex.Targets.expand(ws)
      r = Compiler.compile(expanded)

      udp = Map.new(r.snapshot.udp_routes, &{&1.name, &1})
      assert %{port: 5353, ip_allow: ["10.0.0.0/8"], idle_timeout_ms: 10_000} = udp["udp-dns"]
      assert %{port: 27015} = udp["udp-game"]
      assert [%{address: "198.51.100.53", port: 53}] = service(r, "udp-dns").endpoints
      assert [%{address: "10.0.0.9", port: 27015}] = service(r, "udp-game").endpoints
    end

    test "invalid label values are the compiler's diagnostics, like for containers" do
      {r, []} =
        compile([
          {"a.yaml", "routes:\n  x: {host: x.test, backends: [1.2.3.4:80], ratelimit: lots}\n"}
        ])

      assert [%{code: :invalid_label, workload: "x@1.2.3.4:80"}] = r.diagnostics
    end
  end

  describe "the provider process" do
    setup do
      dir = Path.join(System.tmp_dir!(), "envex-file-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      # The application's Store; only this provider's entries are touched.
      Store.forget(:file)

      on_exit(fn ->
        Store.forget(:file)
        File.rm_rf!(dir)
      end)

      {:ok, dir: dir}
    end

    defp file_workloads, do: Enum.filter(Store.list(), &(&1.provider == :file))

    defp start(dir, resolve) do
      start_supervised!({FileProvider, dir: dir, poll_ms: 60_000, dns_ms: 0, resolve: resolve})

      FileProvider.reload()
    end

    test "loads, reloads on change, reports problems, marks synced", %{dir: dir} do
      File.write!(
        Path.join(dir, "a.yaml"),
        "routes:\n  a: {host: a.test, backends: [1.2.3.4:80]}\n"
      )

      File.write!(Path.join(dir, "notes.txt"), "ignored")
      start(dir, fn _ -> {:error, :nxdomain} end)

      assert Store.synced?([:file])
      assert [%{id: "a@1.2.3.4:80", provider: :file}] = file_workloads()
      assert Store.diagnostics() == []

      File.write!(Path.join(dir, "a.yaml"), "routes: [")
      FileProvider.reload()
      assert file_workloads() == []
      assert [%{code: :file_invalid}] = Store.diagnostics()

      File.rm!(Path.join(dir, "a.yaml"))
      FileProvider.reload()
      assert Store.diagnostics() == []
    end

    test "keeps the last addresses when DNS fails", %{dir: dir} do
      File.write!(
        Path.join(dir, "a.yaml"),
        "routes:\n  a: {host: a.test, backends: [svc.lan:80]}\n"
      )

      {:ok, agent} = Agent.start_link(fn -> {:ok, ["10.0.0.5", "10.0.0.6"]} end)
      start(dir, fn _ -> Agent.get(agent, & &1) end)

      assert file_workloads() |> Enum.map(& &1.id) |> Enum.sort() == [
               "a@10.0.0.5:80",
               "a@10.0.0.6:80"
             ]

      Agent.update(agent, fn _ -> {:error, :timeout} end)
      FileProvider.reload()
      assert length(file_workloads()) == 2
      assert [%{code: :backend_unresolved, level: :warning, message: msg}] = Store.diagnostics()
      assert msg =~ "keeping its last addresses 10.0.0.5, 10.0.0.6"
    end

    test "backends on envex's own networks or loopback are refused", %{dir: dir} do
      File.write!(Path.join(dir, "a.yaml"), """
      routes:
        bad: {host: bad.test, backends: [127.0.0.1:9901, xds.internal:18001]}
        ok: {host: ok.test, backends: [10.9.0.5:80]}
      """)

      start_supervised!(
        {FileProvider,
         dir: dir,
         poll_ms: 60_000,
         dns_ms: 0,
         resolve: fn "xds.internal" -> {:ok, ["172.30.0.4"]} end,
         internal_subnets: [{{127, 0, 0, 0}, 8}, {{172, 30, 0, 0}, 16}]}
      )

      FileProvider.reload()
      assert file_workloads() |> Enum.map(& &1.id) == ["ok@10.9.0.5:80"]

      msgs = Store.diagnostics() |> Enum.map(& &1.message) |> Enum.sort()
      assert [_, _] = msgs
      assert Enum.all?(msgs, &(&1 =~ "envex's own network or loopback"))
    end

    test "a missing directory is a diagnostic", %{dir: dir} do
      start(Path.join(dir, "nope"), fn _ -> {:error, :nxdomain} end)

      assert [%{code: :file_invalid, message: "cannot read the route directory" <> _}] =
               Store.diagnostics()
    end
  end

  test "enable: false switches a route off; enable: true is allowed" do
    yaml = """
    routes:
      off: {host: off.test, enable: false, backends: ["10.1.0.1:80"]}
      on: {host: on.test, enable: true, backends: ["10.1.0.2:80"]}
    tcp:
      db: {port: 5432, enable: false, backends: ["10.1.0.3:5432"]}
    """

    {routes, [], []} = Parser.parse([{"a.yaml", yaml}])
    assert Enum.map(routes, & &1.name) == ["on"]
    refute Map.has_key?(hd(routes).options, "enable")
  end
end
