defmodule Envex.Connector do
  @moduledoc """
  The Connector: routes drawn in the console's visual editor.

  Keeps the document (React Flow `toObject()`) in the data volume:

    * `draft.json`: what the editor shows, saved as you edit;
    * `applied/<n>.json`: every applied version (`current` points at the
      live one), for undo.

  The applied document is compiled (`Envex.Connector.Graph`) into
  workloads for `Envex.Store` (provider `:connector`); container targets
  follow live containers (`Envex.Targets`), external backends are resolved
  here (again every 30 s) and never into envex's own networks.
  `preview/1` shows what applying a document would change in Envoy.
  """

  use GenServer
  require Logger

  alias Envex.{Store, Workload}
  alias Envex.Connector.{Graph, Import}
  alias Envex.Providers.File.Parser

  @provider :connector
  @max_bytes 2_000_000
  @dns_ms 30_000
  @topic "envex:connector"

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  def subscribe, do: Phoenix.PubSub.subscribe(Envex.PubSub, @topic)

  @doc """
  The document the editor should show (the draft, else the applied one),
  with its revision `rev`.
  """
  def draft, do: GenServer.call(__MODULE__, :draft)

  @doc """
  Saves the editor's document as the draft (nothing changes in Envoy).

  With `base_rev` (the revision the editor started from), a save on top of
  a newer draft is refused (`{:error, :conflict}`): another window changed
  it, and an editor left open must never overwrite that. Every change is
  broadcast as `{:draft, rev, by}` so open editors follow along.
  """
  def save_draft(doc, base_rev \\ nil),
    do: GenServer.call(__MODULE__, {:save_draft, doc, base_rev})

  @doc """
  What applying `doc` would change: `{:ok, changes, problems, lost}`.
  `lost` are the addresses that serve now and would stop (a route taken
  over by a block that can't be served, a container no longer wired…).
  """
  def preview(doc) do
    with {:ok, doc} <- check(doc) do
      {ws, problems} = GenServer.call(__MODULE__, {:build, doc})
      # The routes `doc` takes over: removing blocks hands a route back to
      # its labels / file, which then serve it again (not lost).
      {changes, diags, lost} = Envex.Planner.preview(@provider, ws, adopted: adoptions(doc))
      {:ok, changes, problems ++ Enum.filter(diags, &connector?/1), lost}
    end
  end

  @doc "The live (applied) document and its version."
  def applied, do: GenServer.call(__MODULE__, :applied)

  @doc """
  Makes `doc` live and keeps it as a new version. The draft is cleared only
  when it is the document being applied (an apply from elsewhere, such as
  the API, never discards unsaved editor work).
  """
  def apply(doc), do: GenServer.call(__MODULE__, {:apply, doc}, 15_000)

  @doc "Applied versions, newest first: `%{version, at, routes}`."
  def versions, do: GenServer.call(__MODULE__, :versions)

  @doc "Loads an applied version back into the draft (apply it to go back)."
  def restore(version), do: GenServer.call(__MODULE__, {:restore, version})

  @doc """
  Draws label / route-file routes (by name) into the draft as blocks
  (`Envex.Connector.Import`). They take over once the draft is applied.
  Returns the new draft, its revision and, per route, options with no block.
  """
  def import_routes(names) when is_list(names),
    do: GenServer.call(__MODULE__, {:import, names}, 15_000)

  @doc """
  Routes switched off from the console (any source: Connector, labels,
  route files), by route name. Kept in the Connector's directory.
  """
  def disabled, do: :persistent_term.get({__MODULE__, :disabled}, [])

  @doc "Switches a route off (`true`) or back on; the plan is recompiled."
  def set_disabled(route, off?) when is_binary(route) and is_boolean(off?),
    do: GenServer.call(__MODULE__, {:set_disabled, route, off?})

  @doc """
  Label / route-file routes the applied document has taken over (a domain
  block's `adopts`, see `Envex.Connector.Import`). Only routes the Connector
  actually builds count: a taken-over route is never left unserved.
  """
  def adopted, do: :persistent_term.get({__MODULE__, :adopted}, [])

  # ── server ─────────────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    config = Keyword.merge(Application.get_env(:envex, __MODULE__, []), opts)

    state = %{
      dir: config[:dir],
      prefix: Application.get_env(:envex, :core, [])[:label_prefix] || "edge.",
      internal: config[:internal_subnets] || Envex.InternalNetworks.subnets(),
      resolve: config[:resolve] || (&Envex.Providers.File.resolve/1),
      applied: empty(),
      version: 0,
      draft: nil,
      # Starts from the clock, so an editor left open across a restart never
      # holds a revision that looks current.
      rev: System.os_time(:millisecond),
      addresses: %{}
    }

    {:ok, state, {:continue, :load}}
  end

  @impl true
  def handle_continue(:load, state) do
    state = load(state)
    state = install(state)
    Store.mark_synced(@provider)
    Process.send_after(self(), :dns, @dns_ms)
    {:noreply, state}
  end

  @impl true
  def handle_call(:draft, _from, state) do
    doc = state.draft || state.applied

    {:reply,
     %{
       doc: doc,
       version: state.version,
       rev: state.rev,
       dirty: not same_routing?(doc, state.applied)
     }, state}
  end

  def handle_call({:save_draft, _doc, base}, _from, state) when base != nil and base != state.rev,
    do: {:reply, {:error, :conflict}, state}

  def handle_call({:save_draft, doc, _base}, {pid, _}, state) do
    case check(doc) do
      {:ok, doc} ->
        state = %{state | draft: if(doc == state.applied, do: nil, else: doc)}
        write(state.dir, "draft.json", state.draft)
        state = bump(state, pid)
        {:reply, {:ok, state.rev}, state}

      error ->
        {:reply, error, state}
    end
  end

  def handle_call(:applied, _from, state),
    do: {:reply, %{doc: state.applied, version: state.version}, state}

  def handle_call({:build, doc}, _from, state) do
    {ws, problems, state} = build(doc, state)
    {:reply, {ws, problems}, state}
  end

  def handle_call({:apply, doc}, {pid, _}, state) do
    with {:ok, doc} <- check(doc) do
      version = state.version + 1
      write(state.dir, Path.join("applied", "#{version}.json"), %{"at" => now(), "doc" => doc})
      write(state.dir, "current", version)
      draft = if state.draft == doc, do: nil, else: state.draft
      write(state.dir, "draft.json", draft)
      state = install(%{state | applied: doc, version: version, draft: draft}) |> bump(pid)
      Logger.info("connector: applied version #{version}")
      broadcast({:applied, version})
      {:reply, {:ok, version}, state}
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call({:import, names}, {pid, _}, state) do
    workloads = Store.list()
    files = Envex.Providers.File.routes()

    result =
      Enum.reduce_while(names, {:ok, state.draft || state.applied, %{}}, fn name,
                                                                            {:ok, doc, notes} ->
        with {:ok, src} <- Import.source(name, workloads, files, state.prefix),
             {:ok, doc, skipped} <- Import.blocks(src, doc) do
          {:cont, {:ok, doc, if(skipped == [], do: notes, else: Map.put(notes, name, skipped))}}
        else
          {:error, msg} -> {:halt, {:error, msg}}
        end
      end)

    with {:ok, doc, notes} <- result,
         {:ok, doc} <- check(doc) do
      write(state.dir, "draft.json", doc)
      state = bump(%{state | draft: doc}, pid)
      {:reply, {:ok, %{doc: doc, rev: state.rev, skipped: notes}}, state}
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call({:set_disabled, route, off?}, _from, state) do
    list = disabled()
    list = if off?, do: Enum.uniq(list ++ [route]), else: List.delete(list, route)
    write(state.dir, "disabled.json", if(list == [], do: nil, else: list))
    :persistent_term.put({__MODULE__, :disabled}, Enum.sort(list))
    Logger.info("connector: route #{route} #{if off?, do: "disabled", else: "enabled"}")
    Envex.Planner.recompile()
    {:reply, :ok, state}
  end

  def handle_call(:versions, _from, state) do
    {:reply, list_versions(state.dir), state}
  end

  def handle_call({:restore, version}, {pid, _}, state) do
    case read(state.dir, Path.join("applied", "#{version}.json")) do
      %{"doc" => doc} ->
        write(state.dir, "draft.json", doc)
        state = bump(%{state | draft: doc}, pid)
        {:reply, {:ok, doc}, state}

      _ ->
        {:reply, {:error, "no version #{version}"}, state}
    end
  end

  @impl true
  def handle_info(:dns, state) do
    Process.send_after(self(), :dns, @dns_ms)
    {:noreply, install(state)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ── compile ────────────────────────────────────────────────────────────────

  defp install(state) do
    {ws, problems, state} = build(state.applied, state)
    :persistent_term.put({__MODULE__, :adopted}, adoptions(state.applied))
    Store.replace_all(@provider, ws)
    Store.put_diagnostics(@provider, problems)
    Envex.Planner.recompile()
    state
  end

  # Routes taken over: from domain blocks that start at least one route.
  # Never envex's own console route, even from a document that names it
  # (one imported before Import refused it): its label version stays.
  defp adoptions(doc) do
    {routes, _} = Graph.compile(doc)
    started = routes |> Enum.map(&hd(&1.nodes)) |> MapSet.new()

    for n <- doc["nodes"] || [],
        n["type"] == "domain",
        MapSet.member?(started, to_string(n["id"])),
        name = get_in(n, ["data", "adopts"]),
        is_binary(name) and name != "",
        name != Import.console_route(),
        uniq: true,
        do: name
  end

  # Document → workloads and the problems found on the way.
  defp build(doc, state) do
    {routes, problems} = Graph.compile(doc)
    addresses = resolve(routes, state)
    denied? = &Envex.InternalNetworks.internal?(&1, state.internal)

    {ws, denied} =
      routes
      |> Enum.with_index()
      |> Enum.map_reduce([], fn {r, i}, acc ->
        {route_workloads(r, i, addresses, denied?, state.prefix),
         acc ++ denied_problems(r, addresses, denied?)}
      end)

    {List.flatten(ws), problems ++ denied, %{state | addresses: addresses}}
  end

  # A TCP or UDP route: the same workloads a route file's tcp:/udp: entry makes.
  defp route_workloads(%{kind: kind} = r, _i, addresses, denied?, prefix)
       when kind in [:tcp, :udp] do
    containers = for {:container, ref, _} <- r.targets, do: ref
    backends = for {:backend, b} <- r.targets, do: b

    [
      %{
        name: r.name,
        file: "connector",
        options: r.options,
        backends: backends,
        containers: containers,
        kind: kind
      }
    ]
    |> Parser.workloads([], addresses, prefix, denied?)
    |> Enum.map(&%{&1 | provider: @provider, source: "connector"})
  end

  defp route_workloads(r, i, addresses, denied?, prefix) do
    labels =
      Map.new(r.options, fn {k, v} -> {prefix <> k, v} end)
      |> Map.put(prefix <> "enable", "true")

    at = DateTime.from_unix!(i, :microsecond)

    containers =
      for {:container, ref, port} <- r.targets do
        %Workload{
          provider: @provider,
          id: "#{r.name}:#{ref}",
          name: "#{r.name}@#{ref}",
          labels:
            if(port, do: Map.put(labels, prefix <> "port", Integer.to_string(port)), else: labels),
          created_at: at,
          group_hint: r.name,
          source: "connector",
          target: ref
        }
      end

    backends = for {:backend, b} <- r.targets, do: b

    # A redirect route: one workload that only carries its options.
    redirect =
      if Map.has_key?(r.options, "redirect") and r.targets == [] do
        [
          %Workload{
            provider: @provider,
            id: "#{r.name}:redirect",
            name: "#{r.name}@redirect",
            labels: labels,
            created_at: at,
            group_hint: r.name,
            source: "connector"
          }
        ]
      else
        []
      end

    external =
      if backends == [] do
        []
      else
        [%{name: r.name, file: "connector", options: r.options, backends: backends}]
        |> Parser.workloads([], addresses, prefix, denied?)
        |> Enum.map(&%{&1 | provider: @provider, id: "#{r.name}:#{&1.id}", created_at: at})
      end

    redirect ++ containers ++ external
  end

  defp denied_problems(r, addresses, denied?) do
    for {:backend, b} <- r.targets,
        ip <- if(Parser.ip?(b.host), do: [b.host], else: Map.get(addresses, b.host, [])),
        denied?.(ip) do
      Graph.problem(
        List.last(r.nodes),
        "#{b.host}:#{b.port} (#{ip}) is on envex's own network or loopback; not allowed"
      )
    end
  end

  # Host names of external blocks; the last known addresses stay when DNS fails.
  defp resolve(routes, state) do
    hosts =
      for r <- routes, {:backend, b} <- r.targets, not Parser.ip?(b.host), uniq: true, do: b.host

    Map.new(hosts, fn h ->
      case state.resolve.(h) do
        {:ok, [_ | _] = ips} -> {h, ips}
        _ -> {h, Map.get(state.addresses, h, [])}
      end
    end)
  end

  # ── storage ────────────────────────────────────────────────────────────────

  defp load(%{dir: nil} = state), do: state

  defp load(state) do
    version =
      case read(state.dir, "current") do
        n when is_integer(n) -> n
        _ -> 0
      end

    applied =
      case read(state.dir, Path.join("applied", "#{version}.json")) do
        %{"doc" => doc} -> doc
        _ -> empty()
      end

    disabled = for r <- List.wrap(read(state.dir, "disabled.json")), is_binary(r), do: r
    :persistent_term.put({__MODULE__, :disabled}, Enum.sort(disabled))
    %{state | version: version, applied: applied, draft: read(state.dir, "draft.json")}
  end

  defp list_versions(nil), do: []

  defp list_versions(dir) do
    case File.ls(Path.join(dir, "applied")) do
      {:ok, names} ->
        for n <- names,
            {v, ".json"} <- [Integer.parse(n)],
            %{"at" => at, "doc" => doc} <- [read(dir, Path.join("applied", n))] do
          {routes, _} = Graph.compile(doc)
          %{version: v, at: at, routes: length(routes)}
        end
        |> Enum.sort_by(& &1.version, :desc)

      _ ->
        []
    end
  end

  defp read(nil, _), do: nil

  defp read(dir, name) do
    with {:ok, bin} <- File.read(Path.join(dir, name)),
         {:ok, term} <- Jason.decode(bin) do
      term
    else
      _ -> nil
    end
  end

  defp write(nil, _name, _term), do: :ok

  defp write(dir, name, nil) do
    case File.rm(Path.join(dir, name)) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        raise File.Error, reason: reason, action: "remove", path: Path.join(dir, name)
    end
  end

  defp write(dir, name, term) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))
    tmp = path <> ".tmp"
    File.write!(tmp, Jason.encode!(term))
    File.rename!(tmp, path)
  end

  # ── helpers ────────────────────────────────────────────────────────────────

  @doc false
  def check(%{} = doc) do
    cond do
      not is_list(doc["nodes"] || []) or not is_list(doc["edges"] || []) ->
        {:error, "not a Connector document"}

      byte_size(Jason.encode!(doc)) > @max_bytes ->
        {:error, "the document is too large"}

      true ->
        {:ok, Map.take(doc, ["nodes", "edges", "viewport"])}
    end
  end

  def check(_), do: {:error, "not a Connector document"}

  @doc """
  Do two documents route the same? Positions and the viewport are layout,
  not routing: moving a block or zooming never makes the draft "changed".
  """
  def same_routing?(a, b), do: routing(a) == routing(b)

  defp routing(doc) do
    nodes = for n <- doc["nodes"] || [], into: MapSet.new(), do: {n["id"], n["type"], n["data"]}
    edges = for e <- doc["edges"] || [], into: MapSet.new(), do: {e["source"], e["target"]}
    {nodes, edges}
  end

  defp empty,
    do: %{"nodes" => [], "edges" => [], "viewport" => %{"x" => 0, "y" => 0, "zoom" => 1}}

  defp connector?(%{workload: w}) when is_binary(w),
    do: String.starts_with?(w, "cx-") or w == "connector"

  defp connector?(_), do: false

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  # A new revision of the draft, announced to every open editor.
  defp bump(state, by) do
    state = %{state | rev: state.rev + 1}
    broadcast({:draft, state.rev, by})
    state
  end

  defp broadcast(msg), do: Phoenix.PubSub.broadcast(Envex.PubSub, @topic, msg)
end
