defmodule EnvexWeb.RoutesLive do
  use EnvexWeb, :live_view

  alias Envex.Console

  @doc "Events beyond viewing (`EnvexWeb.Auth.authorize/3`)."
  def permission("disable"), do: :operate
  def permission(_), do: :view

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: gettext("Routes"),
       query: "",
       filter: to_form(%{"q" => ""}, as: :filter)
     )
     |> refresh()}
  end

  # /routes?q=… (the topology links here) pre-fills the filter.
  @impl true
  def handle_params(params, _uri, socket) do
    q = params |> Map.get("q", "") |> String.slice(0, 200)

    {:noreply,
     socket
     |> assign(query: String.trim(q), filter: to_form(%{"q" => q}, as: :filter))
     |> refresh()}
  end

  @impl true
  def handle_event("filter", %{"filter" => %{"q" => q}}, socket) do
    {:noreply,
     socket
     |> assign(query: String.trim(q), filter: to_form(%{"q" => q}, as: :filter))
     |> refresh()}
  end

  # Switch a route off or back on (any source); kept by envex.
  def handle_event("disable", %{"route" => name, "off" => off}, socket)
      when is_binary(name) and byte_size(name) <= 300 do
    :ok = Envex.Connector.set_disabled(name, off == "true")

    msg =
      if off == "true",
        do:
          gettext("Route %{name} is disabled. It is listed under Held back until you enable it.",
            name: name
          ),
        else: gettext("Route %{name} is enabled again.", name: name)

    {:noreply, put_flash(socket, :info, msg)}
  end

  def refresh(socket) do
    all = Console.routes(socket.assigns.console)
    shown = filter(all, socket.assigns.query)

    socket
    |> assign(total: length(all), shown: length(shown), rows: shown)
    |> assign(tcp: Console.tcp_routes(socket.assigns.console))
    |> assign(udp: Console.udp_routes(socket.assigns.console))
    |> assign(held: Map.get(socket.assigns.console.plan, :held, []))
    |> stream(:routes, with_traffic(shown, socket.assigns.traffic), reset: true)
  end

  # Once a second while there is traffic: rows update in place.
  def traffic(socket),
    do: stream(socket, :routes, with_traffic(socket.assigns.rows, socket.assigns.traffic))

  defp with_traffic(rows, traffic),
    do: Enum.map(rows, &Map.put(&1, :traffic, traffic.routes[&1.name]))

  defp filter(routes, ""), do: routes

  defp filter(routes, q) do
    q = String.downcase(q)

    Enum.filter(routes, fn r ->
      Enum.any?(
        [r.name, r.path, r.service | r.hosts ++ r.policy.names],
        &String.contains?(String.downcase(&1), q)
      )
    end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      active={:routes}
      health={@health}
      counts={@counts}
      console={@console}
      current_user={@current_user}
      title={gettext("Routes")}
      subtitle={gettext("Host and path rules, in the order Envoy evaluates them.")}
    >
      <:actions>
        <.form for={@filter} id="route-filter" phx-change="filter" phx-submit="filter" class="w-64">
          <label for="route-filter-q" class="sr-only">{gettext("Filter routes")}</label>
          <input
            id="route-filter-q"
            type="search"
            name={@filter[:q].name}
            value={@filter[:q].value}
            placeholder={gettext("Filter by host, path, service, policy…")}
            phx-debounce="150"
            autocomplete="off"
            class="w-full rounded-field border border-base-300 bg-base-100 px-3 py-1.5 text-sm placeholder:text-base-content/45 focus:border-primary focus:outline-none"
          />
        </.form>
      </:actions>

      <.panel :if={@total == 0} id="routes-empty" title={gettext("No routes")}>
        <.empty icon="hero-arrows-right-left" title={gettext("Nothing is routed yet")}>
          <.rich text={gettext("Add labels to a container on the `envex_edge` network:")} />
          <code class="mt-2 block rounded bg-base-200 px-2 py-1 font-mono text-xs">
            -l edge.enable=true -l edge.host=app.example.com -l edge.port=8080
          </code>
        </.empty>
      </.panel>

      <div :if={@total > 0}>
        <p class="mb-2 text-xs text-base-content/60" aria-live="polite">
          {ngettext(
            "Showing %{shown} of %{count} route",
            "Showing %{shown} of %{count} routes",
            @total,
            shown: @shown
          )}
        </p>
        <div
          class="ex-table-wrap bg-base-100"
          tabindex="0"
          role="region"
          aria-labelledby="routes-caption"
        >
          <table class="ex-table">
            <caption id="routes-caption" class="sr-only">{gettext("Routes")}</caption>
            <thead>
              <tr>
                <th scope="col">{gettext("Host")}</th>
                <th scope="col">{gettext("Path")}</th>
                <th scope="col">{gettext("Service")}</th>
                <th scope="col">{gettext("Endpoints")}</th>
                <th scope="col">{gettext("Traffic (last minute)")}</th>
                <th scope="col">{gettext("Options and policies")}</th>
                <th scope="col">{gettext("Status")}</th>
              </tr>
            </thead>
            <tbody id="routes" phx-update="stream">
              <tr :for={{dom_id, r} <- @streams.routes} id={dom_id}>
                <th scope="row" class="font-mono text-[13px]">
                  <span :for={h <- r.hosts} class="block">{h}</span>
                </th>
                <td data-label={gettext("Path")} class="font-mono text-[13px]">
                  {r.path}
                  <span
                    :for={m <- r.matches}
                    class="badge badge-ghost badge-sm font-mono ms-1"
                    title={gettext("Requests must also match this")}
                  >
                    {m}
                  </span>
                </td>
                <td data-label={gettext("Service")}>
                  <.link
                    :if={!r.redirect}
                    navigate={~p"/services" <> "#service-" <> Console.dom_id(r.service)}
                    class="font-mono text-[13px] hover:text-primary hover:underline"
                  >
                    {r.service}
                  </.link>
                  <span :if={r.redirect} class="text-base-content/60">{gettext("redirect")}</span>
                </td>
                <td data-label={gettext("Endpoints")} class="tabular-nums">
                  <.status
                    :if={!r.redirect}
                    status={if r.serving == 0, do: :error, else: :ok}
                    label={gettext("%{up}/%{all} serving", up: r.serving, all: r.endpoints)}
                  />
                  <span
                    :if={r.redirect}
                    class="font-mono text-[13px]"
                    title={gettext("Answered by Envoy with this redirect")}
                  >
                    {r.redirect}
                  </span>
                </td>
                <td data-label={gettext("Traffic")}>
                  <.traffic_figures figures={r.traffic} name={r.name} />
                </td>
                <td data-label={gettext("Options")}>
                  <div class="flex flex-wrap gap-1">
                    <.pill
                      :if={r.file}
                      title={gettext("Declared in the route file %{file}", file: r.file)}
                    >
                      <.icon name="hero-document-text-mini" class="size-3" /> {r.file}
                    </.pill>
                    <.pill
                      :if={r.kubernetes}
                      id={"k8s-" <> r.id}
                      title={kubernetes_title(r.kubernetes)}
                    >
                      <.icon name="hero-cube-mini" class="size-3" /> {r.kubernetes}
                    </.pill>
                    <.pill
                      :if={match?({:verified, _}, r.backend_tls)}
                      tone={:ok}
                      title={
                        gettext("HTTPS to the backend, certificate checked for %{name}",
                          name: elem(r.backend_tls, 1)
                        )
                      }
                    >
                      <.icon name="hero-lock-closed-mini" class="size-3" /> {gettext(
                        "HTTPS to backend"
                      )}
                    </.pill>
                    <.pill
                      :if={r.backend_tls == :insecure}
                      tone={:warning}
                      title={
                        gettext(
                          "HTTPS to the backend without checking its certificate (backend.tls.insecure)"
                        )
                      }
                    >
                      <.icon name="hero-exclamation-triangle-mini" class="size-3" />
                      {gettext("backend cert not checked")}
                    </.pill>
                    <.pill :if={r.https} tone={:ok}>
                      <.icon name="hero-lock-closed-mini" class="size-3" /> HTTPS
                    </.pill>
                    <.pill :if={r.https_redirect}>HTTP → HTTPS</.pill>
                    <.pill :if={r.strip_prefix}>{gettext("strip prefix")}</.pill>
                    <.pill :if={r.middlewares != []} title={gettext("Lua middleware, in order")}>
                      <.icon name="hero-code-bracket-mini" class="size-3" /> {Enum.join(
                        r.middlewares,
                        " → "
                      )}
                    </.pill>
                    <.pill
                      :if={r.path_rewrite != ""}
                      title={gettext("The path the app receives instead")}
                    >
                      → {r.path_rewrite}
                    </.pill>
                    <.pill
                      :for={{svc, pct} <- r.mirrors}
                      title={
                        gettext(
                          "Copies of requests go to %{service} (edge.mirror); visitors only get this route's answers",
                          service: svc
                        )
                      }
                    >
                      <.icon name="hero-document-duplicate-mini" class="size-3" />
                      {if pct < 100,
                        do: gettext("copies %{pct}% → %{service}", pct: pct, service: svc),
                        else: gettext("copies → %{service}", service: svc)}
                    </.pill>
                    <.pill :if={r.timeout_ms > 0}>
                      {gettext("timeout %{ms} ms", ms: r.timeout_ms)}
                    </.pill>
                    <.pill :if={r.priority != 0}>{gettext("priority %{n}", n: r.priority)}</.pill>
                    <.link
                      :for={name <- r.policy.names}
                      navigate={~p"/policies" <> "#policy-" <> Console.dom_id(name)}
                      title={gettext("Policy %{name}", name: name)}
                    >
                      <.pill tone={:primary}>
                        <.icon name="hero-shield-check-mini" class="size-3" /> {name}
                      </.pill>
                    </.link>
                    <.pill
                      :if={r.policy.inline}
                      title={gettext("Options set on this route's own labels")}
                    >
                      {gettext("own options")}
                    </.pill>
                    <span
                      :if={
                        !r.https && !r.strip_prefix && r.timeout_ms == 0 && r.priority == 0 &&
                          r.policy.names == [] && !r.policy.inline && r.mirrors == []
                      }
                      class="text-base-content/40"
                    >—</span>
                  </div>
                  <p :if={r.policy.summary != []} class="mt-1 text-xs text-base-content/65">
                    {Enum.map_join(r.policy.summary, " · ", &dt/1)}
                  </p>
                </td>
                <td data-label={gettext("Status")}>
                  <.status :if={r.diagnostics == []} status={:ok} />
                  <.diagnostics :if={r.diagnostics != []} items={r.diagnostics} compact />
                  <button
                    :if={@can.operate}
                    type="button"
                    id={"disable-" <> r.id}
                    class="btn btn-ghost btn-xs mt-1 -ms-2"
                    phx-click="disable"
                    phx-value-route={r.name}
                    phx-value-off="true"
                    data-confirm={
                      gettext(
                        "Disable route %{name}? Envoy stops serving it until you enable it again.",
                        name: r.name
                      )
                    }
                    title={
                      gettext(
                        "Stop serving this route; its labels, route file or blocks stay as they are"
                      )
                    }
                  >
                    <.icon name="hero-pause-circle-mini" class="size-3.5" /> {gettext("Disable")}
                  </button>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>
      <.panel
        :if={@held != []}
        id="held-routes"
        title={gettext("Held back")}
        subtitle={
          gettext(
            "Routes envex leaves out on purpose: switched off here, or managed in the Connector instead of their labels or route file."
          )
        }
        class="mt-4"
      >
        <div class="overflow-x-auto">
          <table class="w-full text-sm">
            <thead class="text-start text-xs text-base-content/60">
              <tr>
                <th class="py-1 pe-3 font-medium">{gettext("Route")}</th>
                <th class="py-1 pe-3 font-medium">{gettext("Host")}</th>
                <th class="py-1 pe-3 font-medium">{gettext("Declared in")}</th>
                <th class="py-1 font-medium">{gettext("Why")}</th>
              </tr>
            </thead>
            <tbody>
              <tr
                :for={h <- @held}
                id={"held-" <> Console.dom_id(h.name)}
                class="border-t border-base-300 align-top"
              >
                <td class="py-1.5 pe-3 font-mono text-[13px]">{h.name}</td>
                <td class="py-1.5 pe-3 font-mono text-[13px]">
                  <span :for={host <- h.hosts} class="block">{host}{if h.path not in [nil, "/"],
                    do: h.path}</span>
                </td>
                <td class="py-1.5 pe-3">{h.source}</td>
                <td class="py-1.5">
                  <span :if={h.reason == :disabled} class="flex flex-wrap items-center gap-2">
                    <.pill tone={:warning}>{gettext("disabled")}</.pill>
                    <button
                      :if={@can.operate}
                      type="button"
                      id={"enable-" <> Console.dom_id(h.name)}
                      class="btn btn-ghost btn-xs"
                      phx-click="disable"
                      phx-value-route={h.name}
                      phx-value-off="false"
                    >
                      <.icon name="hero-play-circle-mini" class="size-3.5" /> {gettext("Enable")}
                    </button>
                  </span>
                  <span :if={h.reason == :connector}>
                    <.link navigate={~p"/connector"} class="hover:text-primary hover:underline">
                      {gettext("managed in the Connector")}
                    </.link>
                    <span class="text-xs text-base-content/60">
                      — {gettext("remove its blocks there to hand it back")}
                    </span>
                  </span>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </.panel>

      <.panel
        :if={@tcp != []}
        id="tcp-routes"
        title={gettext("TCP routes")}
        subtitle={
          gettext(
            "Ports Envoy forwards as plain TCP (databases and the like). Internal ones are reached from containers as envoy:<port>; public ones are published on this server (ENVEX_TCP_PORTS) and only answer allowed clients. TLS passthrough routes are chosen by the name the client asks for and stay encrypted up to the app; on the HTTPS port they sit next to envex's own sites."
          )
        }
        class="mt-4"
      >
        <div class="overflow-x-auto">
          <table class="w-full text-sm">
            <thead class="text-start text-xs text-base-content/60">
              <tr>
                <th class="py-1 pe-3 font-medium">{gettext("Port")}</th>
                <th class="py-1 pe-3 font-medium">{gettext("Route")}</th>
                <th class="py-1 pe-3 font-medium">{gettext("Reach")}</th>
                <th class="py-1 pe-3 font-medium">{gettext("Allowed clients")}</th>
                <th class="py-1 font-medium">{gettext("Goes to")}</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={t <- @tcp} id={t.id} class="border-t border-base-300 align-top">
                <td class="py-1.5 pe-3 font-mono tabular-nums">
                  {t.port}
                  <span :if={t.https} class="block font-sans text-xs text-base-content/60">
                    {gettext("HTTPS port")}
                  </span>
                </td>
                <td class="py-1.5 pe-3 font-mono text-[13px]">
                  {t.name}
                  <span
                    :if={t.sni_hosts != []}
                    id={"sni-" <> t.id}
                    class="block text-xs text-base-content/70"
                    title={
                      gettext(
                        "TLS passthrough: only connections asking for these names, still encrypted"
                      )
                    }
                  >
                    <.icon name="hero-lock-closed-mini" class="size-3" />
                    {Enum.join(t.sni_hosts, ", ")}
                  </span>
                  <.pill :if={t.kubernetes} id={"k8s-" <> t.id} title={kubernetes_title(t.kubernetes)}>
                    <.icon name="hero-cube-mini" class="size-3" /> {t.kubernetes}
                  </.pill>
                </td>
                <td class="py-1.5 pe-3">
                  <.pill :if={t.public} tone={:warning}>{gettext("public")}</.pill>
                  <.pill :if={!t.public}>{gettext("internal")}</.pill>
                </td>
                <td class="py-1.5 pe-3 font-mono text-[13px]">
                  {cond do
                    t.ip_allow != [] -> Enum.join(t.ip_allow, ", ")
                    t.https -> gettext("anyone")
                    t.kubernetes -> gettext("anyone in the cluster")
                    true -> gettext("anyone on envex_edge")
                  end}
                </td>
                <td class="py-1.5 font-mono text-[13px]">
                  <.status
                    status={if t.serving == 0, do: :error, else: :ok}
                    label={
                      if t.endpoints == [],
                        do: gettext("no endpoint"),
                        else: Enum.join(t.endpoints, ", ")
                    }
                  />
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </.panel>

      <.panel
        :if={@udp != []}
        id="udp-routes"
        title={gettext("UDP routes")}
        subtitle={
          gettext(
            "UDP ports Envoy forwards (DNS, WireGuard, game servers and the like); each client gets its own session, which ends after the idle timeout. Internal ones are reached from containers as envoy:<port>; public ones are published on this server (ENVEX_UDP_PORTS) and drop datagrams from clients that aren't allowed."
          )
        }
        class="mt-4"
      >
        <div class="overflow-x-auto">
          <table class="w-full text-sm">
            <thead class="text-start text-xs text-base-content/60">
              <tr>
                <th class="py-1 pe-3 font-medium">{gettext("Port")}</th>
                <th class="py-1 pe-3 font-medium">{gettext("Route")}</th>
                <th class="py-1 pe-3 font-medium">{gettext("Reach")}</th>
                <th class="py-1 pe-3 font-medium">{gettext("Allowed clients")}</th>
                <th class="py-1 font-medium">{gettext("Goes to")}</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={u <- @udp} id={u.id} class="border-t border-base-300 align-top">
                <td class="py-1.5 pe-3 font-mono tabular-nums">
                  {u.port}<span class="text-base-content/60">/udp</span>
                  <span
                    :if={u.idle_timeout_ms > 0}
                    class="block font-sans text-xs text-base-content/60"
                  >
                    {gettext("idle %{s}s", s: div(u.idle_timeout_ms, 1000))}
                  </span>
                </td>
                <td class="py-1.5 pe-3 font-mono text-[13px]">
                  {u.name}
                  <.pill :if={u.kubernetes} id={"k8s-" <> u.id} title={kubernetes_title(u.kubernetes)}>
                    <.icon name="hero-cube-mini" class="size-3" /> {u.kubernetes}
                  </.pill>
                </td>
                <td class="py-1.5 pe-3">
                  <.pill :if={u.public} tone={:warning}>{gettext("public")}</.pill>
                  <.pill :if={!u.public}>{gettext("internal")}</.pill>
                </td>
                <td class="py-1.5 pe-3 font-mono text-[13px]">
                  {cond do
                    u.ip_allow != [] -> Enum.join(u.ip_allow, ", ")
                    u.kubernetes -> gettext("anyone in the cluster")
                    true -> gettext("anyone on envex_edge")
                  end}
                </td>
                <td class="py-1.5 font-mono text-[13px]">
                  <.status
                    status={if u.serving == 0, do: :error, else: :ok}
                    label={
                      if u.endpoints == [],
                        do: gettext("no endpoint"),
                        else: Enum.join(u.endpoints, ", ")
                    }
                  />
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </.panel>
    </Layouts.app>
    """
  end

  # "HTTPRoute ns/name", "GRPCRoute ns/name", "service ns/svc" or an Ingress's "ns/name".
  defp kubernetes_title("HTTPRoute " <> name),
    do: gettext("From the Kubernetes HTTPRoute %{name}; change it in the cluster", name: name)

  defp kubernetes_title("GRPCRoute " <> name),
    do: gettext("From the Kubernetes GRPCRoute %{name}; change it in the cluster", name: name)

  defp kubernetes_title("TLSRoute " <> name),
    do: gettext("From the Kubernetes TLSRoute %{name}; change it in the cluster", name: name)

  defp kubernetes_title("UDPRoute " <> name),
    do: gettext("From the Kubernetes UDPRoute %{name}; change it in the cluster", name: name)

  defp kubernetes_title("TCPRoute " <> name),
    do: gettext("From the Kubernetes TCPRoute %{name}; change it in the cluster", name: name)

  defp kubernetes_title("service " <> name),
    do: gettext("From the Kubernetes Service %{name}; change it in the cluster", name: name)

  defp kubernetes_title(name),
    do: gettext("From the Kubernetes Ingress %{name}; change it in the cluster", name: name)
end
