defmodule Envex.Middleware do
  @moduledoc """
  Lua middleware: small scripts that run on a route's requests and
  responses, in order (`edge.middlewares=a,b`).

  Defined as labels `edge.middleware.<name>.lua` (+ `.fail_open`), which
  route files (`middlewares:`) and Connector blocks produce. A middleware
  defines `on_request(handle)` and/or `on_response(handle)` with Envoy's
  Lua API; returning `true` (after `handle:respond(...)`) stops the chain.

  A route's middlewares become one Lua script (`script/1`). An error answers
  503 unless that middleware is `fail_open`. Syntax is checked here first,
  because Envoy would reject the whole route configuration over one broken
  script; a broken middleware holds back only the routes that use it. Pure.
  """

  alias Envex.Diagnostic

  @name ~r/^[a-z0-9][a-z0-9-]{0,62}$/
  @max_bytes 64_000

  @type def :: %{
          name: String.t(),
          kind: :lua | :wasm,
          lua: String.t() | nil,
          wasm: String.t() | nil,
          config: String.t(),
          fail_open: boolean()
        }

  @keys ~w(lua wasm config fail_open)
  @module ~r/^[A-Za-z0-9._-]{1,120}\.wasm$/

  @doc "Middleware definitions among a workload's labels, and problems."
  @spec defs(%{String.t() => String.t()}, String.t()) :: {[def()], [Diagnostic.t()]}
  def defs(labels, prefix \\ "edge.") do
    grouped =
      Enum.reduce(labels, %{}, fn {k, v}, acc ->
        case String.split(k, prefix <> "middleware.", parts: 2) do
          ["", rest] ->
            case String.split(rest, ".", parts: 2) do
              [name, key] -> Map.update(acc, name, %{key => v}, &Map.put(&1, key, v))
              _ -> Map.update(acc, rest, %{"?" => v}, &Map.put(&1, "?", v))
            end

          _ ->
            acc
        end
      end)

    grouped
    |> Enum.sort()
    |> Enum.reduce({[], []}, fn {name, kv}, {ok, ds} ->
      case build(name, kv) do
        {:ok, d} ->
          {[d | ok], ds}

        {:error, msg} ->
          {ok,
           [
             Diagnostic.error(:invalid_middleware, "middleware #{name}: #{msg}", policy: name)
             | ds
           ]}
      end
    end)
    |> then(fn {ok, ds} -> {Enum.reverse(ok), Enum.reverse(ds)} end)
  end

  defp build(name, kv) do
    fail_open = String.downcase(kv["fail_open"] || "") in ~w(true 1 yes on)

    cond do
      not Regex.match?(@name, name) ->
        {:error, "names are lowercase letters, digits and -"}

      Map.keys(kv) -- @keys != [] ->
        {:error,
         "unknown key(s) #{Enum.join(Map.keys(kv) -- @keys, ", ")} (use lua, or wasm with config; fail_open)"}

      kv["lua"] not in [nil, ""] and kv["wasm"] not in [nil, ""] ->
        {:error, "either lua or wasm, not both"}

      kv["wasm"] not in [nil, ""] ->
        wasm(name, kv, fail_open)

      kv["lua"] in [nil, ""] ->
        {:error, "lua (a script) or wasm (a module in deploy/wasm) is required"}

      byte_size(kv["lua"]) > @max_bytes ->
        {:error, "the script is too large (64 KB at most)"}

      true ->
        with :ok <- check(kv["lua"]) do
          {:ok,
           %{name: name, kind: :lua, lua: kv["lua"], wasm: nil, config: "", fail_open: fail_open}}
        end
    end
  end

  # A proxy-wasm module from deploy/wasm, with its JSON configuration.
  defp wasm(name, kv, fail_open) do
    file = String.trim(kv["wasm"])

    with true <-
           Regex.match?(@module, file) ||
             {:error, "wasm is a file name in deploy/wasm, like add_header.wasm"},
         {:ok, config} <- json(kv["config"]) do
      {:ok,
       %{name: name, kind: :wasm, lua: nil, wasm: file, config: config, fail_open: fail_open}}
    end
  end

  defp json(nil), do: {:ok, ""}
  defp json(""), do: {:ok, ""}

  defp json(text) do
    case Jason.decode(text) do
      {:ok, value} -> {:ok, Jason.encode!(value)}
      {:error, _} -> {:error, "config must be JSON, like {\"header\": \"x-a\"}"}
    end
  end

  @doc "Lua syntax check: `:ok` or `{:error, \"line N: ...\"}`."
  def check(lua) do
    case :luerl.load(lua, :luerl.init()) do
      {:ok, _chunk, _state} ->
        :ok

      {:error, [{line, _mod, msg} | _], _warnings} ->
        {:error, "Lua syntax error on line #{line}: #{IO.chardata_to_string(msg)}"}

      {:error, errors, _} ->
        {:error, "Lua syntax error: #{inspect(errors)}"}

      _ ->
        {:error, "Lua syntax error"}
    end
  rescue
    _ -> {:error, "Lua syntax error"}
  end

  @doc """
  A route's middlewares as one Lua script for Envoy. Each middleware's code
  runs in its own scope, so their functions and locals never collide.
  """
  @spec script([def()]) :: String.t()
  def script([]), do: ""

  def script(defs) do
    parts =
      for {d, i} <- Enum.with_index(defs, 1) do
        """
        do -- middleware #{d.name}
          local on_request, on_response
        #{indent(d.lua)}
          chain[#{i}] = { name = #{lua_string(d.name)}, fail_open = #{d.fail_open}, on_request = on_request, on_response = on_response }
        end
        """
      end

    """
    -- envex middleware chain (generated): #{Enum.map_join(defs, ", ", & &1.name)}
    local chain = {}
    #{Enum.join(parts, "\n")}
    -- The handle as middleware see it: the same methods, and a note when one
    -- answers (so the chain stops and nothing answers twice).
    local function proxy(handle, state)
      return setmetatable({}, { __index = function(_, k)
        local v = handle[k]
        if type(v) ~= "function" then return v end
        if k == "respond" then
          return function(_, ...) state.responded = true; return handle:respond(...) end
        end
        return function(_, ...) return v(handle, ...) end
      end })
    end

    local function run(handle, phase)
      local state = { responded = false }
      local h = proxy(handle, state)
      for _, m in ipairs(chain) do
        local f = m[phase]
        if f then
          local ok, res = pcall(f, h)
          if not ok then
            handle:logErr("envex middleware " .. m.name .. ": " .. tostring(res))
            if not m.fail_open then
              if phase == "on_request" and not state.responded then
                handle:respond({ [":status"] = "503", ["content-type"] = "text/plain" },
                  "envex: middleware " .. m.name .. " failed\\n")
              end
              return
            end
          elseif res == true or state.responded then
            return
          end
        end
      end
    end

    function envoy_on_request(handle) run(handle, "on_request") end
    function envoy_on_response(handle) run(handle, "on_response") end
    """
  end

  defp indent(code), do: code |> String.split("\n") |> Enum.map_join("\n", &("  " <> &1))
  defp lua_string(s), do: inspect(s)
end
