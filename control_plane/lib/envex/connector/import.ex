defmodule Envex.Connector.Import do
  @moduledoc """
  A route from container labels or a route file → Connector blocks. Pure.

  `source/4` finds what a route (by its name, as the Routes page shows it)
  was declared with: its raw options (label keys without the prefix) and
  where its requests go. `blocks/3` lays that out as blocks and connections
  appended to a document:

      domain → path (with its method / header / query matches) → transform → auth → policy → service → containers
                                                 ↘ redirect

  The domain block carries `adopts: <route>`. Once the document is applied,
  the Connector takes the route over and its label / file version is held
  back (`Envex.Connector.adopted/0`); removing the blocks hands it back.

  Options with no block (an explicit `service` name, `weight`, `mirror`:
  draw copies from the Service block instead) are listed in `skipped`,
  never silently lost.

  Two kinds of route are never imported, because the Connector's copy could
  not be served and would hold back the working one:
    * envex's own console route (`envex-console`): a broken copy would lock
      everyone out of the console, where the Connector itself is edited;
    * routes that reach their containers over another network
      (`edge.network`): Connector containers are reached over `envex_edge`.
  """

  alias Envex.{Compiler, Labels, Workload}

  @type source :: %{
          name: String.t(),
          from: String.t(),
          options: %{String.t() => String.t()},
          targets: [{:container, String.t(), pos_integer() | nil} | {:backend, map()}]
        }

  @domain ~w(host tls tls.redirect servers)
  @path ~w(path path.exact path.regex strip_prefix backend.path timeout priority)
  @service ~w(protocol healthcheck.path backend.tls backend.tls.servername backend.tls.insecure backend.host)
  @redirect ~w(redirect redirect.code)
  # Set by the blocks themselves, or meaningless in the Connector.
  @dropped ~w(enable port network service weight mirror mirror.percent)

  # envex's own console route (deploy/compose.yaml: edge.service).
  @console "envex-console"

  @doc "The name of envex's own console route, which the Connector never takes over."
  def console_route, do: @console

  # ── where a route comes from ───────────────────────────────────────────────

  @doc """
  The declaration of route `name`: from the oldest labelled container whose
  route it is (replicas are targets), or from a route file.
  """
  @spec source(String.t(), [Workload.t()], [map()], String.t()) ::
          {:ok, source()} | {:error, String.t()}
  def source(name, workloads, file_routes, prefix \\ "edge.")

  def source(@console, _workloads, _file_routes, _prefix),
    do:
      {:error,
       "route #{@console} is envex's own console: the Connector never takes it over " <>
         "(a copy that can't be served would lock everyone out of the console)"}

  def source(name, workloads, file_routes, prefix) do
    found =
      case label_source(name, workloads, prefix) do
        :none -> file_source(name, file_routes)
        other -> other
      end

    with {:ok, src} <- found, do: importable(src)
  end

  # The Connector reaches containers over envex_edge only: a route that
  # names another network would become unreachable once imported.
  defp importable(%{options: %{"network" => net}, name: name}) when net not in [nil, ""],
    do:
      {:error,
       "route #{name} reaches its containers over network #{inspect(net)} (edge.network); " <>
         "the Connector reaches containers over envex_edge only, so it can't take this route over"}

  defp importable(src), do: {:ok, src}

  @doc """
  Whether route `name` can be imported: `:ok` or `{:error, reason}`, for the
  Connector's locked blocks (no Import button when it can't).
  """
  @spec check(String.t(), [Workload.t()], [map()], String.t()) :: :ok | {:error, String.t()}
  def check(name, workloads, file_routes, prefix \\ "edge.") do
    with {:ok, _} <- source(name, workloads, file_routes, prefix), do: :ok
  end

  defp label_source(name, workloads, prefix) do
    matches =
      for w <- workloads,
          w.provider == :docker,
          {:ok, specs, _, _} <- [Labels.parse_all(w.labels, prefix)],
          spec <- specs,
          Compiler.route_name(w, spec) == name,
          do: {w, spec}

    case Enum.sort_by(matches, fn {w, _} ->
           {DateTime.to_unix(w.created_at, :microsecond), w.id}
         end) do
      [] ->
        :none

      [{%Workload{server: s}, _} | _] when is_binary(s) ->
        {:error, "route #{name} runs on server #{s}; only this server's routes can be imported"}

      [{leader, spec} | _] = all ->
        options = Labels.route_options(leader.labels, prefix) |> Map.get(spec.name, %{})

        targets =
          if spec.redirect,
            do: [],
            else:
              all
              |> Enum.map(fn {w, s} -> {:container, w.group_hint || w.name, s.port} end)
              |> Enum.uniq()

        {:ok, %{name: name, from: "labels", options: options, targets: targets}}
    end
  end

  defp file_source(name, routes) do
    case Enum.find(routes, &((&1.options["service"] || &1.name) == name)) do
      nil ->
        {:error, "route #{name} is not defined by labels or a route file here"}

      %{kind: kind} when kind in [:tcp, :udp] ->
        {:error,
         "route #{name} is a #{String.upcase(to_string(kind))} route; only HTTP routes can be imported yet"}

      r ->
        port = r.options["port"] && Integer.parse(r.options["port"])
        port = with {p, ""} <- port, do: p, else: (_ -> nil)

        targets =
          Enum.map(Map.get(r, :containers, []), &{:container, &1, port}) ++
            Enum.map(r.backends, &{:backend, &1})

        {:ok, %{name: name, from: "file #{r.file}", options: r.options, targets: targets}}
    end
  end

  # ── blocks ─────────────────────────────────────────────────────────────────

  @doc """
  Appends the blocks for `source` to `doc`, below what is there. Returns the
  new document and the options that have no block.
  """
  @spec blocks(source(), map()) :: {:ok, map(), [String.t()]} | {:error, String.t()}
  def blocks(%{name: name} = src, doc) do
    nodes = doc["nodes"] || []

    if Enum.any?(nodes, &(get_in(&1, ["data", "adopts"]) == name)) do
      {:error, "route #{name} is already in the Connector"}
    else
      {:ok, build(src, doc), skipped(src.options)}
    end
  end

  defp build(src, doc) do
    nodes = doc["nodes"] || []
    taken = MapSet.new(nodes, &to_string(&1["id"]))
    base = slug(src.name)
    o = src.options

    {auth, auth_keys} = auth(o)
    {transform, transform_keys} = transform(o)
    match_keys = o |> Map.keys() |> Enum.filter(&match_key?/1)

    used =
      @domain ++
        @path ++ @service ++ @redirect ++ @dropped ++ auth_keys ++ transform_keys ++ match_keys

    {policy, _} = policy(Map.drop(o, used))

    chain =
      [
        {"domain", domain(o, src.name)},
        if(Enum.any?(@path, &Map.has_key?(o, &1)) or match_keys != [],
          do: {"path", path(o)}
        ),
        transform && {"transform", transform},
        auth && {"auth", auth},
        policy && {"policy", policy},
        if(o["redirect"],
          do: {"redirect", %{"url" => o["redirect"], "code" => o["redirect.code"] || "308"}},
          else: {"service", service(o)}
        )
      ]
      |> Enum.reject(&is_nil/1)

    ends = if o["redirect"], do: [], else: Enum.map(src.targets, &endpoint/1)

    {ids, _} =
      Enum.map_reduce(chain ++ ends, taken, fn {type, data}, taken ->
        id = unique(block_id(base, type, data), taken)
        {id, MapSet.put(taken, id)}
      end)

    {chain_ids, end_ids} = Enum.split(ids, length(chain))
    y0 = next_row(nodes)

    new_nodes =
      Enum.zip(chain_ids, chain)
      |> Enum.with_index()
      |> Enum.map(fn {{id, {type, data}}, i} -> node(id, type, data, i * 260, y0) end)

    end_x = length(chain) * 260

    new_nodes =
      new_nodes ++
        (Enum.zip(end_ids, ends)
         |> Enum.with_index()
         |> Enum.map(fn {{id, {type, data}}, i} -> node(id, type, data, end_x, y0 + i * 90) end))

    last = List.last(chain_ids)

    edges =
      Enum.zip(chain_ids, tl(chain_ids)) ++ Enum.map(end_ids, &{last, &1})

    new_edges = for {s, t} <- edges, do: %{"id" => "e-#{s}-#{t}", "source" => s, "target" => t}

    doc
    |> Map.put("nodes", nodes ++ new_nodes)
    |> Map.put("edges", (doc["edges"] || []) ++ new_edges)
  end

  # Block ids name the route (`cx-<domain>-<path>`): the domain block takes
  # the route's name, the path block its path ("/api" → "api").
  defp block_id(base, "domain", _), do: base
  defp block_id(_, "path", %{"value" => v}), do: (slug(v) != "" && slug(v)) || "root"
  defp block_id(base, type, _), do: "#{base}-#{type}"

  defp node(id, type, data, x, y),
    do: %{"id" => id, "type" => type, "position" => %{"x" => x, "y" => y}, "data" => data}

  # Below the lowest block already drawn.
  defp next_row([]), do: 0

  defp next_row(nodes) do
    nodes
    |> Enum.map(&(get_in(&1, ["position", "y"]) || 0))
    |> Enum.max()
    |> then(&(round(&1) + 160))
  end

  defp unique(id, taken) do
    if MapSet.member?(taken, id),
      do:
        Enum.find_value(2..10_000, &(not MapSet.member?(taken, "#{id}-#{&1}") && "#{id}-#{&1}")),
      else: id
  end

  defp slug(name),
    do: name |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-")

  # ── one block each ─────────────────────────────────────────────────────────

  defp domain(o, name) do
    %{
      # As the editor writes it: one per line in a text box.
      "hosts" => Enum.join(split(o["host"]), "\n"),
      "tls" => o["tls"] == "true",
      "redirect" => o["tls.redirect"] != "false",
      "adopts" => name
    }
    |> put("servers", o["servers"] && split(o["servers"]))
  end

  defp path(o) do
    {match, value} =
      cond do
        o["path.exact"] -> {"exact", o["path.exact"]}
        o["path.regex"] -> {"regex", o["path.regex"]}
        true -> {"prefix", o["path"] || "/"}
      end

    %{"match" => match, "value" => value}
    |> put("strip_prefix", o["strip_prefix"] && o["strip_prefix"] == "true")
    |> put("rewrite", o["backend.path"])
    |> put("timeout", o["timeout"])
    |> put("priority", o["priority"])
    |> put("method", o["match.method"])
    |> put("headers", match_rows(o, "match.header."))
    |> put("query", match_rows(o, "match.query."))
  end

  # match.header.<name>[.regex] → [%{"name", "value", "regex"}], by name.
  defp match_rows(o, prefix) do
    rows =
      for {^prefix <> rest, v} <- o, rest != "" do
        {name, regex} =
          case String.split_at(rest, -6) do
            {n, ".regex"} when n != "" -> {n, true}
            _ -> {rest, false}
          end

        %{"name" => name, "value" => v, "regex" => regex}
      end

    if rows == [], do: nil, else: Enum.sort_by(rows, & &1["name"])
  end

  defp match_key?("match.method"), do: true
  defp match_key?("match.header." <> _), do: true
  defp match_key?("match.query." <> _), do: true
  defp match_key?(_), do: false

  defp service(o) do
    %{}
    |> put("protocol", o["protocol"])
    |> put("healthcheck_path", o["healthcheck.path"])
    |> put("backend_tls", o["backend.tls"] && o["backend.tls"] == "true")
    |> put("servername", o["backend.tls.servername"])
    |> put("insecure", o["backend.tls.insecure"] && o["backend.tls.insecure"] == "true")
    |> put("backend_host", o["backend.host"])
  end

  # One auth kind becomes an Auth block; anything mixed stays policy options.
  defp auth(o) do
    basic = for {"basicauth." <> _ = k, _} <- o, do: k
    forward = for {"forwardauth." <> _ = k, _} <- o, do: k

    signin =
      if o["signin"] == "envex",
        do: ["signin" | for({"signin." <> _ = k, _} <- o, do: k)],
        else: []

    case {basic, forward, signin} do
      {[_ | _], [], []} ->
        users = for {"basicauth.users." <> u, h} <- o, into: %{}, do: {u, h}
        {%{"kind" => "basic", "users" => users} |> put("realm", o["basicauth.realm"]), basic}

      {[], [_ | _], []} ->
        {%{"kind" => "forward", "url" => o["forwardauth.url"]}
         |> put(
           "response_headers",
           o["forwardauth.response_headers"] && split(o["forwardauth.response_headers"])
         ), forward}

      {[], [], ["signin" | _]} ->
        {%{"kind" => "signin"}
         |> put("groups", o["signin.groups"] && split(o["signin.groups"]))
         |> put("users", o["signin.users"] && split(o["signin.users"])), signin}

      _ ->
        {nil, []}
    end
  end

  defp transform(o) do
    sets = [
      {"request_set", "headers.request.set."},
      {"response_set", "headers.response.set."},
      {"query_set", "query.set."}
    ]

    removes = [
      {"request_remove", "headers.request.remove"},
      {"response_remove", "headers.response.remove"},
      {"query_remove", "query.remove"}
    ]

    {data, keys} =
      Enum.reduce(sets, {%{}, []}, fn {field, prefix}, {d, ks} ->
        found = for {^prefix <> name = k, v} <- o, do: {k, name, v}

        if found == [],
          do: {d, ks},
          else:
            {Map.put(d, field, Map.new(found, fn {_, n, v} -> {n, v} end)),
             ks ++ Enum.map(found, &elem(&1, 0))}
      end)

    {data, keys} =
      Enum.reduce(removes, {data, keys}, fn {field, key}, {d, ks} ->
        case o[key] do
          nil -> {d, ks}
          v -> {Map.put(d, field, split(v)), [key | ks]}
        end
      end)

    if data == %{}, do: {nil, []}, else: {data, keys}
  end

  # Named policies (`policies`) and every other option (rate limit, CORS,
  # compression, IP allow-list, middlewares by name …).
  defp policy(rest) do
    {named, options} = Map.pop(rest, "policies")
    use = if named, do: split(named), else: []

    if use == [] and options == %{},
      do: {nil, []},
      else: {%{"use" => use, "options" => options}, Map.keys(rest)}
  end

  defp endpoint({:container, ref, port}),
    do: {"container", %{"container" => ref} |> put("port", port)}

  defp endpoint({:backend, b}) do
    scheme = if b[:tls], do: "https://", else: ""
    {"external", %{"backend" => "#{scheme}#{b.host}:#{b.port}"}}
  end

  defp skipped(o),
    do: o |> Map.take(~w(service weight mirror mirror.percent)) |> Map.keys() |> Enum.sort()

  defp split(nil), do: []

  defp split(s),
    do: s |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  defp put(map, _k, nil), do: map
  defp put(map, _k, false), do: map
  defp put(map, k, v), do: Map.put(map, k, v)
end
