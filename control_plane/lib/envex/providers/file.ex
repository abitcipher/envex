defmodule Envex.Providers.File do
  @moduledoc """
  Routes to backends outside Docker, from YAML files (`*.yaml`, `*.yml`) in
  one directory (`ENVEX_FILE_DIR`). Format: `Envex.Providers.File.Parser`.

  Polls the directory (every 2 s by default; inotify is unreliable on bind
  mounts) and re-reads it when any file changes. Backend host names are
  resolved here, and again every 30 s; when a lookup fails the last known
  addresses are kept, with a warning.
  """

  use GenServer
  require Logger

  alias Envex.{Diagnostic, Store}
  alias Envex.Providers.File.Parser

  @provider :file

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Re-reads the directory now (tests, and the console after an edit)."
  def reload(server \\ __MODULE__), do: GenServer.call(server, :reload)

  @impl true
  def init(opts) do
    config = Keyword.merge(Application.get_env(:envex, __MODULE__, []), opts)

    state = %{
      dir: config[:dir],
      poll_ms: config[:poll_ms] || 2_000,
      dns_ms: config[:dns_ms] || 30_000,
      resolve: config[:resolve] || (&resolve/1),
      prefix: Application.get_env(:envex, :core, [])[:label_prefix] || "edge.",
      internal: config[:internal_subnets] || Envex.InternalNetworks.subnets(),
      signature: nil,
      resolved_at: nil,
      addresses: %{}
    }

    {:ok, state, {:continue, :load}}
  end

  @impl true
  def handle_continue(:load, state) do
    state = load(state, true)
    Store.mark_synced(@provider)
    schedule(state)
    {:noreply, state}
  end

  @impl true
  def handle_call(:reload, _from, state), do: {:reply, :ok, load(state, true)}

  @impl true
  def handle_info(:poll, state) do
    state = load(state, false)
    schedule(state)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp schedule(state), do: Process.send_after(self(), :poll, state.poll_ms)

  # ── work ───────────────────────────────────────────────────────────────────

  defp load(state, force?) do
    case read_dir(state.dir) do
      {:ok, files} ->
        signature = :erlang.phash2(files)
        now = System.monotonic_time(:millisecond)
        dns_due? = state.resolved_at == nil or now - state.resolved_at >= state.dns_ms

        if force? or signature != state.signature or dns_due? do
          apply_files(%{state | signature: signature}, files, now)
        else
          state
        end

      {:error, msg} ->
        Store.replace_all(@provider, [])
        Store.put_diagnostics(@provider, [Parser.diag(state.dir, nil, msg)])
        %{state | signature: nil}
    end
  end

  defp apply_files(state, files, now) do
    {routes, policies, diags} = Parser.parse(files)
    {addresses, dns_diags} = lookup(Parser.hostnames(routes), routes, state)

    denied? = &Envex.InternalNetworks.internal?(&1, state.internal)

    Store.replace_all(
      @provider,
      Parser.workloads(routes, policies, addresses, state.prefix, denied?)
    )

    Store.put_diagnostics(
      @provider,
      diags ++ dns_diags ++ Parser.denied(routes, addresses, denied?)
    )

    if diags != [],
      do: Logger.warning("route files: #{length(diags)} problem(s), see the console")

    %{state | addresses: addresses, resolved_at: now}
  end

  # Fresh addresses where DNS answers; the last known ones where it doesn't.
  defp lookup(hosts, routes, state) do
    hosts
    |> Task.async_stream(&{&1, state.resolve.(&1)}, timeout: 5_000, on_timeout: :kill_task)
    |> Enum.zip(hosts)
    |> Enum.reduce({%{}, []}, fn
      {{:ok, {host, {:ok, [_ | _] = ips}}}, _}, {acc, ds} ->
        {Map.put(acc, host, ips), ds}

      {result, host}, {acc, ds} ->
        why =
          case result do
            {:ok, {_, {:error, reason}}} -> inspect(reason)
            {:ok, {_, {:ok, []}}} -> "no IPv4 address"
            {:exit, _} -> "timeout"
          end

        known = Map.get(state.addresses, host, [])

        msg =
          "backend host #{host} does not resolve (#{why}); " <>
            if(known == [],
              do: "its routes have no backend from it",
              else: "keeping its last addresses #{Enum.join(known, ", ")}"
            )

        d =
          Diagnostic.warning(:backend_unresolved, msg,
            workload: "file",
            route: route_of(host, routes)
          )

        {if(known == [], do: acc, else: Map.put(acc, host, known)), ds ++ [d]}
    end)
  end

  defp route_of(host, routes),
    do:
      routes
      |> Enum.filter(fn r -> Enum.any?(r.backends, &(&1.host == host)) end)
      |> Enum.map_join(", ", & &1.name)

  @doc false
  def resolve(host) do
    case :inet.getaddrs(String.to_charlist(host), :inet) do
      {:ok, ips} -> {:ok, ips |> Enum.map(&(&1 |> :inet.ntoa() |> to_string())) |> Enum.sort()}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "The routes in the route files as written (for the Connector's import)."
  def routes do
    dir = Application.get_env(:envex, __MODULE__, [])[:dir]

    case read_dir(dir) do
      {:ok, files} -> files |> Envex.Providers.File.Parser.parse() |> elem(0)
      {:error, _} -> []
    end
  end

  defp read_dir(nil), do: {:error, "no route directory configured"}

  defp read_dir(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        files =
          for n <- Enum.sort(names),
              Path.extname(n) in [".yaml", ".yml"],
              not String.starts_with?(n, "."),
              path = Path.join(dir, n),
              File.regular?(path),
              do: {n, read(path)}

        {:ok, files}

      {:error, reason} ->
        {:error, "cannot read the route directory: #{:file.format_error(reason)}"}
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, content} -> content
      {:error, reason} -> {:error, "cannot read: #{:file.format_error(reason)}"}
    end
  end
end
