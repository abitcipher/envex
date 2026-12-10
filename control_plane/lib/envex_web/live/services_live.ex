defmodule EnvexWeb.ServicesLive do
  use EnvexWeb, :live_view

  alias Envex.Console

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(:page_title, gettext("Services")) |> refresh()}
  end

  def refresh(socket) do
    state = socket.assigns.console
    services = Console.services(state)

    socket
    |> assign(:has_services, services != [])
    |> assign(:envoys, state.envoy |> Map.keys() |> Enum.sort())
    |> assign(:unrouted, Console.unrouted(state))
    |> assign(:rows, services)
    |> stream(:services, with_traffic(services, socket.assigns.traffic), reset: true)
  end

  def traffic(socket),
    do: stream(socket, :services, with_traffic(socket.assigns.rows, socket.assigns.traffic))

  defp with_traffic(rows, traffic),
    do: Enum.map(rows, &Map.put(&1, :traffic, traffic.services[&1.name]))

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      active={:services}
      health={@health}
      counts={@counts}
      console={@console}
      current_user={@current_user}
      title={gettext("Services")}
      subtitle={
        gettext(
          "Upstream clusters and their endpoints, as Docker, route files and each Envoy see them."
        )
      }
    >
      <.panel
        :if={@unrouted != []}
        id="unrouted"
        title={gettext("Labelled but not routed")}
        subtitle={gettext("These containers asked for traffic but aren't getting any")}
        class="mb-4 border-warning/50"
      >
        <ul class="divide-y divide-base-300">
          <li :for={u <- @unrouted} id={u.id} class="py-2">
            <p class="font-mono text-sm font-medium">{u.name}</p>
            <.diagnostics items={u.diagnostics} compact />
            <p :if={u.diagnostics == []} class="text-sm text-base-content/60">
              {gettext("Waiting for the next plan…")}
            </p>
          </li>
        </ul>
      </.panel>

      <.panel :if={!@has_services} id="services-empty" title={gettext("No services")}>
        <.empty icon="hero-server-stack" title={gettext("No upstream services yet")} />
      </.panel>

      <div id="services" phx-update="stream" class="space-y-4">
        <.panel
          :for={{dom_id, s} <- @streams.services}
          id={dom_id}
          title={s.name}
          subtitle={
            "#{s.protocol} · " <>
              ngettext("%{count} endpoint", "%{count} endpoints", length(s.endpoints)) <>
              if(s.health_check,
                do: " · " <> gettext("active health check %{check}", check: s.health_check),
                else: ""
              )
          }
        >
          <:actions>
            <.pill :for={r <- s.routes} tone={:primary}>{r}</.pill>
          </:actions>
          <div class="mb-3" id={"#{dom_id}-traffic"}>
            <.traffic_figures figures={s.traffic} name={s.name} />
          </div>
          <.empty :if={s.endpoints == []} icon="hero-no-symbol" title={gettext("No endpoints")}>
            {gettext("Envoy answers 503 for this service. Check the containers' health.")}
          </.empty>
          <div
            :if={s.endpoints != []}
            class="ex-table-wrap"
            tabindex="0"
            role="region"
            aria-labelledby={"#{dom_id}-caption"}
          >
            <table class="ex-table">
              <caption id={"#{dom_id}-caption"} class="sr-only">
                {gettext("Endpoints of %{service}", service: s.name)}
              </caption>
              <thead>
                <tr>
                  <th scope="col">{gettext("Address")}</th>
                  <th scope="col">{gettext("Container")}</th>
                  <th scope="col">Docker</th>
                  <th :for={e <- @envoys} scope="col">Envoy {e}</th>
                  <th scope="col">{gettext("Weight")}</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={e <- s.endpoints} id={"#{dom_id}-#{Console.dom_id(e.address)}"}>
                  <th scope="row" class="font-mono text-[13px]">{e.address}</th>
                  <td data-label={gettext("Container")}>
                    <span class="font-mono text-[13px]">{e.container || "—"}</span>
                    <span :if={e.container_id} class="block font-mono text-xs text-base-content/50">{e.container_id}</span>
                  </td>
                  <td data-label="Docker">
                    <.status status={if e.draining, do: :draining, else: e.docker_health} />
                  </td>
                  <td :for={node <- @envoys} data-label={"Envoy #{node}"}>
                    <%= case e.envoy[node] do %>
                      <% nil -> %>
                        <.status status={:pending} label={gettext("not in Envoy yet")} />
                      <% h -> %>
                        <.status status={envoy_status(h)} label={String.downcase(h.health)} />
                        <span class="block text-xs tabular-nums text-base-content/55">
                          {gettext("%{req} req · %{conn} conn", req: h.rq_total, conn: h.cx_active)}{if h.rq_error >
                                                                                                          0,
                                                                                                        do:
                                                                                                          " · " <>
                                                                                                            gettext(
                                                                                                              "%{n} err",
                                                                                                              n:
                                                                                                                h.rq_error
                                                                                                            )}
                        </span>
                    <% end %>
                  </td>
                  <td data-label={gettext("Weight")} class="tabular-nums">{e.weight}</td>
                </tr>
              </tbody>
            </table>
          </div>
        </.panel>
      </div>
    </Layouts.app>
    """
  end

  defp envoy_status(%{health: "HEALTHY", flags: []}), do: :ok
  defp envoy_status(%{health: "DRAINING"}), do: :draining
  defp envoy_status(%{health: "HEALTHY"}), do: :warning
  defp envoy_status(_), do: :error
end
