defmodule EnvexWeb.OverviewLive do
  use EnvexWeb, :live_view

  alias Envex.Console

  @impl true
  def mount(_params, _session, socket) do
    socket = socket |> assign(:page_title, gettext("Overview")) |> refresh()
    {:ok, if(connected?(socket), do: traffic(socket), else: socket)}
  end

  # Once a second while there is traffic: link widths and colours only.
  def traffic(socket),
    do:
      push_event(socket, "topology:traffic", %{
        edges: Console.link_traffic(socket.assigns.graph, socket.assigns.traffic)
      })

  def refresh(socket) do
    state = socket.assigns.console
    graph = Console.topology(state)

    socket
    |> assign(:nodes, Console.nodes(state))
    |> assign(:diagnostics, state.plan.diagnostics)
    |> assign(:recent, Console.timeline(8))
    |> push_topology(graph)
  end

  # Push only when the graph changed. Most refreshes (Envoy stats, ACKs)
  # leave it untouched. `data-graph` covers the first render.
  defp push_topology(%{assigns: %{graph: graph}} = socket, graph), do: socket

  defp push_topology(socket, graph),
    do: socket |> assign(:graph, graph) |> push_event("topology", graph)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      active={:overview}
      health={@health}
      counts={@counts}
      console={@console}
      current_user={@current_user}
      title={gettext("Overview")}
      subtitle={gettext("Live routing state, from Docker labels to what every Envoy runs.")}
    >
      <div class="grid grid-cols-2 gap-3 md:grid-cols-3 xl:grid-cols-5">
        <.stat
          id="stat-hosts"
          label={gettext("Hosts")}
          value={@counts.hosts}
          hint={ngettext("%{count} route", "%{count} routes", @counts.routes)}
          navigate={~p"/routes"}
        />
        <.stat
          id="stat-services"
          label={gettext("Services")}
          value={@counts.services}
          hint={
            ngettext("%{count} container", "%{count} containers", @counts.containers) <>
              if(@counts.file_routes > 0,
                do: " · " <> gettext("%{n} from files", n: @counts.file_routes),
                else: ""
              ) <>
              if(@counts[:k8s_pods] > 0,
                do:
                  " · " <>
                    ngettext("%{count} Kubernetes pod", "%{count} Kubernetes pods", @counts.k8s_pods),
                else: ""
              )
          }
          navigate={~p"/services"}
        />
        <.stat
          id="stat-endpoints"
          label={gettext("Endpoints")}
          value={@counts.endpoints}
          hint={
            if @counts.draining > 0,
              do: gettext("%{n} draining", n: @counts.draining),
              else: gettext("all serving")
          }
          tone={if @counts.draining > 0, do: :warning, else: :neutral}
          navigate={~p"/services"}
        />
        <.stat
          id="stat-proxies"
          label={gettext("Envoy proxies")}
          value={@counts.nodes}
          hint={sync_hint(@nodes)}
          tone={proxy_tone(@nodes)}
          navigate={~p"/proxies"}
        />
        <.stat
          id="stat-problems"
          label={gettext("Problems")}
          value={@counts.errors}
          hint={ngettext("%{count} warning", "%{count} warnings", @counts.warnings)}
          tone={if @counts.errors > 0, do: :error, else: :ok}
          navigate={~p"/services"}
        />
      </div>

      <.panel
        id="traffic-panel"
        title={gettext("Traffic")}
        subtitle={gettext("Last minute, as Envoy reports it (pushed every second)")}
        class="mt-4"
      >
        <:actions>
          <.link
            navigate={~p"/requests"}
            class="inline-flex items-center gap-1 rounded-field px-2 py-1 text-xs text-base-content/65 hover:bg-base-200 hover:text-base-content"
          >
            <.icon name="hero-queue-list-mini" class="size-4" /> {gettext("Live requests")}
          </.link>
        </:actions>
        <div class="grid gap-4 md:grid-cols-[repeat(3,minmax(0,1fr))_minmax(0,1.4fr)]">
          <div id="traffic-rate">
            <p class="text-xs font-medium text-base-content/60">{gettext("Requests per second")}</p>
            <p class="mt-1 text-2xl font-semibold">{rate(@traffic.totals.rps)}</p>
            <.sparkline
              series={@traffic.totals.series}
              class="mt-2 h-8 w-full"
              label={
                gettext("Requests per second, last 60 seconds: now %{rate}, peak %{peak}",
                  rate: rate(@traffic.totals.rps),
                  peak: Enum.max([0 | @traffic.totals.series])
                )
              }
            />
          </div>
          <div id="traffic-errors">
            <p class="text-xs font-medium text-base-content/60">{gettext("Server errors (5xx)")}</p>
            <p class={["mt-1 text-2xl font-semibold", @traffic.totals.errors > 0 && "text-error"]}>
              {percent(@traffic.totals.error_rate)}
            </p>
            <p class="mt-0.5 text-xs text-base-content/60">
              {ngettext(
                "%{errors} of %{count} request",
                "%{errors} of %{count} requests",
                @traffic.totals.requests,
                errors: @traffic.totals.errors
              )}
            </p>
          </div>
          <div id="traffic-latency">
            <p class="text-xs font-medium text-base-content/60">{gettext("Latency p95")}</p>
            <p class="mt-1 text-2xl font-semibold">{ms(@traffic.totals.p95_ms)}</p>
            <p class="mt-0.5 text-xs text-base-content/60">
              {gettext("median %{ms}", ms: ms(@traffic.totals.p50_ms))}
            </p>
          </div>
          <div id="traffic-top">
            <p class="text-xs font-medium text-base-content/60">{gettext("Busiest routes")}</p>
            <p :if={@traffic.routes == %{}} class="mt-1 text-sm text-base-content/55">
              {gettext("No requests in the last minute.")}
            </p>
            <ol :if={@traffic.routes != %{}} class="mt-1 space-y-1 text-sm">
              <li
                :for={{name, f} <- top_routes(@traffic.routes)}
                class="flex items-baseline justify-between gap-3"
              >
                <.link
                  navigate={~p"/routes?#{[q: name]}"}
                  class="truncate font-mono text-[13px] hover:text-primary hover:underline"
                >
                  {name}
                </.link>
                <span class="shrink-0 text-xs tabular-nums text-base-content/70">
                  {rate(f.rps)}/s<span :if={f.errors > 0} class="text-error"> · {percent(f.error_rate)} 5xx</span>
                </span>
              </li>
            </ol>
          </div>
        </div>
      </.panel>

      <div class="mt-4">
        <.panel
          id="topology-panel"
          title={gettext("Topology")}
          subtitle={gettext("Hover or focus a node to trace its path · select it to open details")}
        >
          <:actions>
            <.link
              navigate={~p"/settings" <> "#group-topology"}
              class="inline-flex items-center gap-1 rounded-field px-2 py-1 text-xs text-base-content/65 hover:bg-base-200 hover:text-base-content"
            >
              <.icon name="hero-cog-6-tooth-mini" class="size-4" /> {gettext("View settings")}
            </.link>
          </:actions>
          <figure>
            <div
              id="topology"
              phx-hook="Topology"
              phx-update="ignore"
              data-graph={Jason.encode!(@graph)}
              data-t={Jason.encode!(topology_strings())}
              data-mode={Envex.Settings.get(@prefs, "topology_view")}
              class="ex-topology"
            >
              <p data-topology-note role="status" class="mb-2 text-xs text-warning empty:hidden"></p>
              <div data-canvas class="min-h-40 text-sm text-base-content/60"></div>
            </div>
            <figcaption class="mt-2 text-xs text-base-content/55">
              {gettext("The same data is listed in:")}
              <.link navigate={~p"/routes"} class="underline">{gettext("Routes")}</.link>,
              <.link navigate={~p"/services"} class="underline">{gettext("Services")}</.link>
            </figcaption>
          </figure>
        </.panel>
      </div>

      <div class="mt-4 grid gap-4 lg:grid-cols-2">
        <div class="contents">
          <.panel
            id="sync-panel"
            title={gettext("xDS sync")}
            subtitle={gettext("Per Envoy, per resource type")}
          >
            <.empty :if={@nodes == []} icon="hero-cpu-chip" title={gettext("No Envoy connected")}>
              {gettext("Envoy connects to xds_server on startup. Check the envoy container's logs.")}
            </.empty>
            <ul :if={@nodes != []} class="space-y-3">
              <li :for={n <- @nodes} id={"sync-#{n.id}"}>
                <div class="flex items-center justify-between gap-2 text-sm">
                  <span class="font-mono font-medium">{n.node_id}</span>
                  <.status status={n.status} />
                </div>
                <div class="mt-1.5 grid grid-cols-4 gap-1.5">
                  <.pill
                    :for={t <- n.types}
                    tone={type_tone(t.status)}
                    class="justify-center"
                    title={type_title(t)}
                  >
                    {t.type}
                  </.pill>
                </div>
              </li>
            </ul>
          </.panel>

          <.panel id="problems-panel" title={gettext("Problems")}>
            <.empty :if={@diagnostics == []} icon="hero-check-circle" title={gettext("No problems")}>
              {gettext("Every labelled container is routed as declared.")}
            </.empty>
            <.diagnostics :if={@diagnostics != []} items={Enum.take(@diagnostics, 8)} />
          </.panel>
        </div>
      </div>

      <.panel id="recent-panel" title={gettext("Recent activity")} class="mt-4">
        <:actions>
          <.link navigate={~p"/timeline"} class="text-xs font-medium text-primary hover:underline">
            {gettext("Full timeline")} →
          </.link>
        </:actions>
        <.empty :if={@recent == []} icon="hero-clock" title={gettext("Nothing yet")} />
        <ol :if={@recent != []} class="divide-y divide-base-300">
          <li :for={e <- @recent} id={"recent-#{e.id}"} class="flex items-start gap-3 py-2 text-sm">
            <.status status={level_status(e.level)} label="" class="mt-1.5" />
            <span class="min-w-0 flex-1">
              <span class="font-medium">{dt(e.title)}</span>
              <span :if={e.detail} class="block truncate text-xs text-base-content/60">{dt(e.detail)}</span>
            </span>
            <span class="shrink-0 text-xs text-base-content/55"><.ago at={e.at} /></span>
          </li>
        </ol>
      </.panel>
    </Layouts.app>
    """
  end

  defp sync_hint([]), do: gettext("none connected")

  defp sync_hint(nodes) do
    case Enum.count(nodes, &(&1.status == :nack)) do
      0 -> gettext("all in sync")
      n -> ngettext("%{count} rejected a config", "%{count} rejected a config", n)
    end
  end

  defp proxy_tone([]), do: :warning
  defp proxy_tone(nodes), do: if(Enum.any?(nodes, &(&1.status == :nack)), do: :error, else: :ok)

  def type_tone(:ok), do: :ok
  def type_tone(:pending), do: :info
  def type_tone(:nack), do: :error
  def type_tone(_), do: :neutral

  def type_title(%{status: :nack} = t),
    do: gettext("%{type} rejected: %{error}", type: t.type, error: t.error)

  def type_title(%{status: :pending} = t),
    do: gettext("%{type} version %{version} sent, awaiting ACK", type: t.type, version: t.pending)

  def type_title(%{status: :ok} = t),
    do: gettext("%{type} version %{version} accepted", type: t.type, version: t.acked)

  def type_title(t), do: gettext("%{type}: not subscribed", type: t.type)

  def level_status(:error), do: :error
  def level_status(:warning), do: :warning
  def level_status(_), do: :ok

  defp top_routes(routes) do
    routes |> Enum.sort_by(fn {_, f} -> {-f.rps, -f.requests} end) |> Enum.take(5)
  end

  # Texts of the topology island (assets/ts/topology), keyed by their English
  # msgid; placeholders stay for the island to fill (assets/ts/i18n.ts).
  defp topology_strings do
    keep = fn names -> for n <- names, do: {n, "%{#{n}}"} end

    %{
      "Hosts" => gettext("Hosts"),
      "Routes" => gettext("Routes"),
      "Services" => gettext("Services"),
      "Endpoints" => gettext("Endpoints"),
      "Host" => gettext("Host"),
      "Route" => gettext("Route"),
      "Service" => gettext("Service"),
      "Endpoint" => gettext("Endpoint"),
      "healthy" => gettext("healthy"),
      "draining" => gettext("draining"),
      "no healthy endpoint" => gettext("no healthy endpoint"),
      "Topology minimap" => gettext("Topology minimap"),
      "No routes yet. Start a container with edge.enable=true." =>
        gettext("No routes yet. Start a container with edge.enable=true."),
      "The interactive view failed to load; showing the classic view." =>
        gettext("The interactive view failed to load; showing the classic view."),
      "Topology: %{parts}." => gettext("Topology: %{parts}.", keep.(~w(parts)a)),
      "%{count} nodes." => gettext("%{count} nodes.", keep.(~w(count)a)),
      "status: %{status}" => gettext("status: %{status}", keep.(~w(status)a)),
      "%{from} → %{to}: no traffic in the last 10 s" =>
        gettext("%{from} → %{to}: no traffic in the last 10 s", keep.(~w(from to)a)),
      "%{from} → %{to}: %{rps} req/s, %{err}% 5xx" =>
        gettext("%{from} → %{to}: %{rps} req/s, %{err}% 5xx", keep.(~w(from to rps err)a))
    }
  end
end
