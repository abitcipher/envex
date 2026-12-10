defmodule Envex.MiddlewareTest do
  use ExUnit.Case, async: true

  alias Envex.{Compiler, Middleware, Workload}

  defp w(name, labels),
    do: %Workload{
      provider: :docker,
      id: name <> "-id",
      name: name,
      labels: Map.put(labels, "edge.enable", "true"),
      networks: %{"envex_edge" => "10.0.0.2"},
      exposed_ports: [80]
    }

  @tag_lua "function on_request(h) h:headers():add('x-a', '1') end"

  test "definitions: syntax checked, names and keys validated" do
    {[%{name: "tag", fail_open: true}], []} =
      Middleware.defs(%{
        "edge.middleware.tag.lua" => @tag_lua,
        "edge.middleware.tag.fail_open" => "true"
      })

    {[], [d1, d2, d3]} =
      Middleware.defs(%{
        "edge.middleware.bad.lua" => "function x( end",
        "edge.middleware.Big.lua" => "x = 1",
        "edge.middleware.k.lua" => "x = 1",
        "edge.middleware.k.nope" => "1"
      })

    msgs = Enum.map([d1, d2, d3], & &1.message) |> Enum.sort()
    assert Enum.any?(msgs, &(&1 =~ "middleware bad: Lua syntax error on line 1"))
    assert Enum.any?(msgs, &(&1 =~ "middleware Big: names are lowercase"))
    assert Enum.any?(msgs, &(&1 =~ "middleware k: unknown key(s) nope"))
  end

  test "the chain script parses and keeps middlewares apart" do
    s =
      Middleware.script([
        %{name: "a", lua: @tag_lua, fail_open: false},
        %{name: "b", lua: "local function on_response(h) end", fail_open: true}
      ])

    assert Middleware.check(s) == :ok
    assert s =~ "chain[1] = { name = \"a\", fail_open = false"
    assert s =~ "chain[2] = { name = \"b\", fail_open = true"
  end

  test "routes use middleware by name; unknown, broken or conflicting ones hold the route back" do
    r =
      Compiler.compile([
        w("defs", %{"edge.middleware.tag.lua" => @tag_lua, "edge.middleware.broken.lua" => "x(("}),
        %{
          w("ok", %{"edge.host" => "ok.test", "edge.middlewares" => "tag"})
          | networks: %{"envex_edge" => "10.0.0.3"}
        },
        w("missing", %{"edge.host" => "m.test", "edge.middlewares" => "nope"}),
        w("uses-broken", %{"edge.host" => "b.test", "edge.middlewares" => "broken"}),
        w("clash", %{"edge.middleware.tag.lua" => "x = 2"})
      ])

    # The conflicting second definition of tag makes it unusable everywhere.
    assert r.snapshot.routes == []
    msgs = Enum.map(r.diagnostics, & &1.message)
    assert Enum.any?(msgs, &(&1 =~ "middleware nope is not defined"))
    assert Enum.any?(msgs, &(&1 =~ "middleware broken can't be used"))
    assert Enum.any?(msgs, &(&1 =~ "middleware tag is defined differently"))

    r =
      Compiler.compile([
        w("defs", %{"edge.middleware.tag.lua" => @tag_lua}),
        %{w("ok", %{"edge.host" => "ok.test", "edge.middlewares" => "tag"}) | id: "ok-2"}
      ])

    [route] = r.snapshot.routes
    assert route.middlewares == ["tag"]
    assert route.lua_script =~ "envex middleware chain (generated): tag"
  end

  test "route files define middleware; Connector blocks do too" do
    yaml = """
    middlewares:
      tag: {lua: "function on_request(h) end", fail_open: true}
    routes:
      a: {host: a.test, backends: [10.0.0.9:80], middlewares: [tag]}
    """

    {routes, defs, []} = Envex.Providers.File.Parser.parse([{"m.yaml", yaml}])
    r = Compiler.compile(Envex.Providers.File.Parser.workloads(routes, defs, %{}))
    assert [%{middlewares: ["tag"]}] = r.snapshot.routes

    doc = %{
      "nodes" => [
        %{"id" => "d", "type" => "domain", "data" => %{"hosts" => "c.test"}},
        %{
          "id" => "m1",
          "type" => "middleware",
          "data" => %{"lua" => "function on_request(h) end"}
        },
        %{"id" => "c", "type" => "container", "data" => %{"container" => "web"}}
      ],
      "edges" => [%{"source" => "d", "target" => "m1"}, %{"source" => "m1", "target" => "c"}]
    }

    {[cx], []} = Envex.Connector.Graph.compile(doc)
    assert cx.options["middlewares"] == "cx-m1"
    assert cx.options["middleware.cx-m1.lua"] == "function on_request(h) end"
  end

  describe "wasm" do
    test "definitions: a module file and JSON config; not both lua and wasm" do
      {[d], []} =
        Middleware.defs(%{
          "edge.middleware.greet.wasm" => "add_header.wasm",
          "edge.middleware.greet.config" => ~s({"header": "x-a"})
        })

      assert %{kind: :wasm, wasm: "add_header.wasm", config: ~s({"header":"x-a"})} = d

      {[], ds} =
        Middleware.defs(%{
          "edge.middleware.a.wasm" => "../etc/passwd",
          "edge.middleware.b.wasm" => "x.wasm",
          "edge.middleware.b.config" => "{nope",
          "edge.middleware.c.wasm" => "x.wasm",
          "edge.middleware.c.lua" => "x = 1"
        })

      msgs = Enum.map(ds, & &1.message)
      assert Enum.any?(msgs, &(&1 =~ "middleware a: wasm is a file name"))
      assert Enum.any?(msgs, &(&1 =~ "middleware b: config must be JSON"))
      assert Enum.any?(msgs, &(&1 =~ "middleware c: either lua or wasm"))
    end

    test "routes: Lua first as a script, Wasm in order; a missing or quarantined module holds the route" do
      labels = %{
        "edge.middleware.greet.wasm" => "add_header.wasm",
        "edge.middleware.greet.config" => ~s({"value": "hi"}),
        "edge.middleware.tag.lua" => @tag_lua,
        "edge.middleware.ghost.wasm" => "missing.wasm"
      }

      ws = [
        w("defs", labels),
        %{w("ok", %{"edge.host" => "ok.test", "edge.middlewares" => "greet,tag"}) | id: "ok-2"},
        %{w("gone", %{"edge.host" => "g.test", "edge.middlewares" => "ghost"}) | id: "gone-2"}
      ]

      r = Compiler.compile(ws, wasm_modules: ["add_header.wasm"])
      [route] = r.snapshot.routes
      assert route.lua_script =~ "chain (generated): tag"

      assert [%{name: "greet", module: "add_header.wasm", config: ~s({"value":"hi"})}] =
               route.wasm

      assert Enum.any?(
               r.diagnostics,
               &(&1.message =~ "module missing.wasm is not in deploy/wasm")
             )

      failed = %{
        "greet" =>
          Envex.WasmQuarantine.fingerprint(%{
            module: "add_header.wasm",
            config: ~s({"value":"hi"})
          })
      }

      r = Compiler.compile(ws, wasm_modules: ["add_header.wasm"], wasm_failed: failed)
      assert r.snapshot.routes == []
      assert Enum.any?(r.diagnostics, &(&1.message =~ "Envoy couldn't load this plugin"))

      # A changed config is tried again.
      changed = Map.put(labels, "edge.middleware.greet.config", ~s({"value": "hello"}))

      r =
        Compiler.compile([w("defs", changed) | tl(ws)],
          wasm_modules: ["add_header.wasm"],
          wasm_failed: failed
        )

      assert [_] = r.snapshot.routes
    end

    test "route files: config as a YAML map; Envoy's refusal names the plugin" do
      yaml = """
      middlewares:
        greet: {wasm: add_header.wasm, config: {header: x-greet, value: hi}}
      """

      {[], [m], []} = Envex.Providers.File.Parser.parse([{"w.yaml", yaml}])
      assert Jason.decode!(m.options["config"]) == %{"header" => "x-greet", "value" => "hi"}

      assert Envex.WasmQuarantine.plugin_in("Unable to create Wasm plugin greet-2") == "greet-2"
      assert Envex.WasmQuarantine.plugin_in("something else") == nil
    end
  end
end
