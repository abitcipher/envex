defmodule EnvexWeb.ProxiesLive do
  use EnvexWeb, :live_view

  alias Envex.Console
  import EnvexWeb.OverviewLive, only: [type_tone: 1]

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(:page_title, gettext("Envoy proxies")) |> refresh()}
  end

  def refresh(socket) do
    nodes = Console.nodes(socket.assigns.console)
    socket |> assign(:has_nodes, nodes != []) |> stream(:nodes, nodes, reset: true)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      active={:proxies}
      health={@health}
      counts={@counts}
      console={@console}
      current_user={@current_user}
      title={gettext("Envoy proxies")}
      subtitle={gettext("Connected data-plane nodes and the config version each one accepted.")}
    >
      <.panel :if={!@has_nodes} id="proxies-empty" title={gettext("No Envoy connected")}>
        <.empty icon="hero-cpu-chip" title={gettext("Waiting for Envoy")}>
          {gettext(
            "Envoy dials xds_server (port 18000) from its bootstrap. If xds_server is down, the status bar says so."
          )}
        </.empty>
      </.panel>

      <div id="nodes" phx-update="stream" class="grid gap-4 lg:grid-cols-2">
        <.panel
          :for={{dom_id, n} <- @streams.nodes}
          id={dom_id}
          title={n.node_id}
          subtitle={"#{n.version} · " <> gettext("cluster %{name}", name: n.cluster)}
        >
          <:actions><.status status={n.status} /></:actions>

          <dl class="grid grid-cols-2 gap-x-4 gap-y-2 text-sm sm:grid-cols-3">
            <div>
              <dt class="text-xs text-base-content/60">{gettext("Connected")}</dt><dd>
                <.ago at={n.connected_at} />
              </dd>
            </div>
            <div>
              <dt class="text-xs text-base-content/60">{gettext("Peer")}</dt><dd class="font-mono text-[13px]">
                {n.peer}
              </dd>
            </div>
            <div :if={n.admin}>
              <dt class="text-xs text-base-content/60">{gettext("Admin")}</dt>
              <dd :if={n.admin.reachable?}>
                <.status
                  status={if n.admin.ready, do: :ok, else: :warning}
                  label={n.admin.server_info.state}
                />
                <span class="text-xs text-base-content/55">
                  {gettext("up %{uptime}", uptime: n.admin.server_info.uptime)}
                </span>
              </dd>
              <dd :if={!n.admin.reachable?}>
                <.status status={:error} label={gettext("unreachable")} />
              </dd>
            </div>
          </dl>

          <div class="ex-table-wrap mt-4" tabindex="0" role="region" aria-labelledby={"#{dom_id}-xds"}>
            <table class="ex-table">
              <caption id={"#{dom_id}-xds"} class="sr-only">
                {gettext("xDS state of %{node}", node: n.node_id)}
              </caption>
              <thead>
                <tr>
                  <th scope="col">{gettext("Type")}</th>
                  <th scope="col">{gettext("State")}</th>
                  <th scope="col">{gettext("Accepted version")}</th>
                  <th scope="col">{gettext("Detail")}</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={t <- n.types}>
                  <th scope="row" class="font-mono">{t.type}</th>
                  <td data-label={gettext("State")}>
                    <.pill tone={type_tone(t.status)}>{state_label(t.status)}</.pill>
                  </td>
                  <td data-label={gettext("Accepted version")} class="font-mono text-xs">
                    {t.acked || "—"}
                  </td>
                  <td data-label={gettext("Detail")} class="text-xs">
                    <span :if={t.status == :pending}>
                      {gettext("sent")} <span class="font-mono">{t.pending}</span>
                    </span>
                    <span :if={t.status == :nack} class="text-error">
                      {gettext("rejected")} <span class="font-mono">{t.nacked}</span>: {t.error}
                    </span>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>

          <p class="mt-3 text-xs">
            <.link
              navigate={~p"/inspector?tab=actual&node=#{n.node_id}"}
              class="font-medium text-primary hover:underline"
            >
              {gettext("Compare intended vs. running config")} →
            </.link>
          </p>
        </.panel>
      </div>
    </Layouts.app>
    """
  end

  defp state_label(:ok), do: gettext("in sync")
  defp state_label(:pending), do: gettext("applying")
  defp state_label(:nack), do: gettext("rejected")
  defp state_label(_), do: gettext("not subscribed")
end
