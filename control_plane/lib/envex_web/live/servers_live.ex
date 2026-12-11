defmodule EnvexWeb.ServersLive do
  use EnvexWeb, :live_view

  alias Envex.{Console, Remote, Servers}

  @doc "Events beyond viewing (`EnvexWeb.Auth.authorize/3`)."
  def permission(event) when event in ~w(add validate revoke dismiss_kit), do: :administer
  def permission(_), do: :view

  @impl true
  def mount(_params, _session, socket) do
    {host, port} = Remote.endpoint()

    {:ok,
     socket
     |> assign(page_title: gettext("Servers"), endpoint: "#{host}:#{port}", kit: nil)
     |> assign(:form, to_form(%{"name" => ""}, as: :server))
     |> refresh()}
  end

  def refresh(socket) do
    routes =
      case Envex.Planner.current() do
        %{snapshot: %{routes: r}} -> r ++ tcp_as_routes()
        _ -> []
      end

    servers =
      Servers.overview(Console.nodes(socket.assigns.console), Remote.servers(), reports(), routes)

    assign(socket, :servers, servers)
  end

  defp tcp_as_routes do
    case Envex.Planner.current() do
      %{snapshot: %{tcp_routes: t}} -> Enum.map(t, &%{servers: &1.servers})
      _ -> []
    end
  end

  defp reports do
    Envex.Providers.Remote.summary()
  catch
    :exit, _ -> %{}
  end

  @impl true
  def handle_event("validate", %{"server" => p}, socket),
    do: {:noreply, assign(socket, :form, to_form(p, as: :server))}

  def handle_event("add", %{"server" => %{"name" => name}}, socket) do
    name = name |> String.trim() |> String.downcase()

    case Remote.kit_archive(name) do
      {:ok, token} ->
        {:noreply,
         socket
         |> assign(:kit, %{name: name, token: token})
         |> assign(:form, to_form(%{"name" => ""}, as: :server))
         |> refresh()}

      {:error, msg} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Can't add %{name}: %{reason}", name: inspect(name), reason: dt(msg))
         )}
    end
  end

  def handle_event("revoke", %{"name" => name}, socket) do
    case Remote.revoke(name) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           gettext("Server %{name} revoked: its Envoy and agent are refused from now on.",
             name: name
           )
         )
         |> refresh()}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("%{name} has no certificate.", name: name))}
    end
  end

  def handle_event("dismiss_kit", _params, socket), do: {:noreply, assign(socket, :kit, nil)}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      active={:servers}
      health={@health}
      counts={@counts}
      console={@console}
      current_user={@current_user}
      title={gettext("Servers")}
      subtitle={
        gettext(
          "Every server with an Envoy managed by envex: this one and remote ones. A route is served by every server unless it names some (edge.servers, the Connector's Servers field); a remote server's own containers are served there only."
        )
      }
    >
      <div id="servers" class="grid gap-4 lg:grid-cols-2">
        <.panel
          :for={s <- @servers}
          id={"server-#{s.name}"}
          title={s.name}
          subtitle={
            if s.local?,
              do: gettext("This server: envex runs here (ENVEX_SERVER)."),
              else:
                gettext(
                  "A remote server: its Envoy and agent connect to %{endpoint} with mutual TLS.",
                  endpoint: @endpoint
                )
          }
        >
          <:actions>
            <.pill :if={s.local?} tone={:neutral}>{gettext("this server")}</.pill>
            <.status status={status_tone(s.status)} label={status_label(s.status)} />
          </:actions>

          <dl class="grid grid-cols-2 gap-x-4 gap-y-3 text-sm sm:grid-cols-3">
            <div>
              <dt class="text-xs text-base-content/60">{gettext("Envoys")}</dt>
              <dd>
                <span :if={s.envoys == []} class="text-base-content/60">
                  {gettext("none connected")}
                </span>
                <span :for={e <- s.envoys} class="block">
                  <span class="block font-mono text-[13px]">{e.node_id}</span>
                  <span class="block text-xs text-base-content/55">{e.version}</span>
                </span>
              </dd>
            </div>
            <div>
              <dt class="text-xs text-base-content/60">{gettext("Routes served")}</dt>
              <dd>
                {s.routes}
                <span :if={s.own_routes > 0} class="text-xs text-base-content/55">
                  ({gettext("%{n} only here", n: s.own_routes)})
                </span>
              </dd>
            </div>
            <div :if={!s.local?}>
              <dt class="text-xs text-base-content/60">{gettext("Agent")}</dt>
              <dd :if={s.agent}>
                {ngettext("%{count} container", "%{count} containers", s.agent.containers)} ·
                <.ago at={s.agent.at} />
              </dd>
              <dd :if={!s.agent} class="text-base-content/60">{gettext("no report yet")}</dd>
            </div>
            <div :if={!s.local?}>
              <dt class="text-xs text-base-content/60">{gettext("Certificate")}</dt>
              <dd :if={s.certificate}>
                {gettext("issued %{date}", date: String.slice(s.certificate, 0, 10))}
              </dd>
              <dd :if={!s.certificate} class="text-error">{gettext("none (refused)")}</dd>
            </div>
          </dl>

          <div :if={s.envoys != []} class="mt-3 flex flex-wrap gap-1.5">
            <.pill :for={t <- Enum.flat_map(s.envoys, & &1.types)} tone={type_tone(t.status)}>
              {t.type}
            </.pill>
          </div>

          <div class="mt-4 flex flex-wrap items-center gap-4 text-sm">
            <.link
              :if={s.envoys != []}
              navigate={~p"/proxies"}
              class="font-medium text-primary hover:underline"
            >
              {gettext("Envoy details")} →
            </.link>
            <button
              :if={@can.administer and !s.local? and s.certificate}
              type="button"
              phx-click="revoke"
              phx-value-name={s.name}
              data-confirm={
                gettext(
                  "Revoke server “%{name}”? Its Envoy is disconnected at once and keeps its last config until you stop it; its containers are no longer routed.",
                  name: s.name
                )
              }
              class="ms-auto text-error underline-offset-2 hover:underline"
            >
              {gettext("Revoke")}
            </button>
          </div>
        </.panel>
      </div>

      <.panel
        :if={@can.administer}
        id="add-server"
        title={gettext("Add a server")}
        subtitle={
          gettext(
            "Creates the server's certificate and a kit to install there: Envoy, the agent (it reports that server's containers) and a read-only Docker socket proxy. They connect to %{endpoint}; this server must publish that port (ENVEX_REMOTE_PORT) and allow the new server's address through its firewall. Adding a name again replaces its certificate (the old kit stops working).",
            endpoint: @endpoint
          )
        }
        class="mt-4"
      >
        <.form
          for={@form}
          id="add-server-form"
          phx-change="validate"
          phx-submit="add"
          class="flex flex-wrap items-end gap-3"
        >
          <div class="min-w-48 flex-1">
            <label for="server-name" class="mb-1 block text-xs font-medium text-base-content/70">
              {gettext("Server name")}
            </label>
            <input
              id="server-name"
              name={@form[:name].name}
              value={@form[:name].value}
              placeholder="eu-2"
              autocomplete="off"
              pattern="[a-z0-9][a-z0-9-]{0,39}"
              required
              class="w-full rounded-field border border-base-300 bg-base-100 px-3 py-2 font-mono text-sm focus:border-primary focus:outline-none"
            />
          </div>
          <button type="submit" class="btn btn-primary btn-sm">{gettext("Create kit")}</button>
        </.form>

        <div
          :if={@kit}
          id="kit"
          role="status"
          class="mt-4 rounded-field border border-success/40 bg-success/5 p-3 text-sm"
        >
          <p class="mb-2 font-medium">
            {gettext("Kit for %{name} is ready (one download, within 15 minutes).", name: @kit.name)}
          </p>
          <a
            href={~p"/servers/kit/#{@kit.token}?name=#{@kit.name}"}
            class="btn btn-sm btn-success"
            phx-click="dismiss_kit"
          >
            <.icon name="hero-arrow-down-tray" class="size-4" />
            {gettext("Download %{file}", file: "envex-remote-#{@kit.name}.tar.gz")}
          </a>
          <p class="mt-3 text-xs text-base-content/70">{gettext("Then, on the new server:")}</p>
          <pre class="mt-1 overflow-x-auto rounded-field bg-base-200 p-2 font-mono text-xs"><code>tar -xzf envex-remote-{@kit.name}.tar.gz -C /opt<%= if Envex.Remote.local_agent_image?() do %>
    # load envex's image there (from this server):
    #   docker save {Envex.Remote.agent_image()} | ssh root@&lt;new server&gt; docker load<% end %>
    /opt/envex-remote/install.sh</code></pre>
        </div>
      </.panel>
    </Layouts.app>
    """
  end

  defp status_tone(:ok), do: :ok
  defp status_tone(:pending), do: :warning
  defp status_tone(:offline), do: :warning
  defp status_tone(_), do: :error

  defp status_label(:ok), do: gettext("connected")
  defp status_label(:pending), do: gettext("applying")
  defp status_label(:nack), do: gettext("config rejected")
  defp status_label(:offline), do: gettext("no Envoy")
  defp status_label(:unknown), do: gettext("no certificate")

  defp type_tone(:ok), do: :ok
  defp type_tone(:pending), do: :warning
  defp type_tone(:nack), do: :error
  defp type_tone(_), do: :neutral
end
