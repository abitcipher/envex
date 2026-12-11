defmodule EnvexWeb.ConnectorLive do
  @moduledoc """
  Connector: the visual route editor (a React Flow island, `Connector` hook).

  The island edits the document; this LiveView keeps it (`Envex.Connector`
  draft, saved as you edit), and sends back what the page shows next to it:
  the container palette, per-block status and the locked routes from labels
  and files. Apply previews the change in Envoy first.
  """

  use EnvexWeb, :live_view

  alias Envex.{Connector, DockerActions}
  alias Envex.Connector.{Graph, Status}

  @operator_events ~w(draft apply connect container_action logs import restore)

  @doc "Events beyond viewing (`EnvexWeb.Auth.authorize/3`)."
  def permission(event) when event in @operator_events, do: :operate
  def permission(_), do: :view

  @impl true
  def mount(_params, _session, socket) do
    %{doc: doc, version: version, dirty: dirty, rev: rev} = Connector.draft()

    if connected?(socket) do
      Connector.subscribe()
      Envex.Domains.subscribe()
      Envex.Domains.check(Status.doc_hosts(doc))
      :timer.send_interval(60_000, :recheck_domains)
    end

    {:ok,
     socket
     |> assign(
       page_title: gettext("Connector"),
       doc: doc,
       version: version,
       dirty: dirty,
       rev: rev,
       state_key: nil,
       preview: nil,
       versions: []
     )
     |> refresh()
     |> sync()}
  end

  # On every (re)connect: the draft and its revision. An editor whose last
  # save matches it just continues on the new revision (after a restart,
  # say); one that differs shows the current draft.
  defp sync(socket) do
    if connected?(socket),
      do:
        push_event(socket, "connector:sync", %{doc: socket.assigns.doc, rev: socket.assigns.rev}),
      else: socket
  end

  @doc "Called by the console hook when the plan or containers change."
  def refresh(socket) do
    state = view_state(socket)
    key = :erlang.phash2(state)

    if key == socket.assigns.state_key do
      socket
    else
      socket
      |> assign(state_key: key, view_state: state)
      |> push_event("connector:state", state)
    end
  end

  defp view_state(socket) do
    console = socket.assigns.console
    edge = Application.get_env(:envex, :core, [])[:edge_network] || "envex_edge"

    %{
      palette: Status.palette(console.workloads, edge),
      nodes:
        Status.nodes(socket.assigns.doc, console.plan.diagnostics, console.workloads, edge,
          domains: Envex.Domains.results(),
          certs: Envex.Certs.status(),
          tcp_public: Envex.TcpPorts.configured(),
          udp_public: Envex.UdpPorts.configured()
        ),
      locked: Status.locked(Envex.Console.snapshot(console), importable_fun(console)),
      version: socket.assigns.version,
      dirty: socket.assigns.dirty,
      docker_actions: DockerActions.available?() and socket.assigns.can.operate,
      read_only: not socket.assigns.can.operate,
      wasm_modules: Envex.WasmModules.list(),
      # Published TCP ports, as written (15432-15440, 3307).
      tcp_ports: Enum.map(Envex.TcpPorts.configured(), &Envex.TcpPorts.text/1),
      udp_ports: Enum.map(Envex.UdpPorts.configured(), &Envex.UdpPorts.text/1),
      servers: Envex.Servers.connected()
    }
  end

  defp apply_doc(doc, socket) do
    case Connector.apply(doc) do
      {:ok, version} ->
        %{rev: rev} = Connector.draft()

        {:reply, %{version: version, rev: rev},
         socket
         |> assign(doc: doc, version: version, rev: rev, dirty: false, preview: nil)
         |> put_flash(:info, gettext("Applied version %{version}.", version: version))
         |> refresh()}

      {:error, msg} ->
        {:reply, %{error: msg}, socket}
    end
  end

  # Which label / file routes Import can take over (not envex's console,
  # not routes on another network).
  defp importable_fun(console) do
    files = Envex.Providers.File.routes()
    prefix = Application.get_env(:envex, :core, [])[:label_prefix] || "edge."
    &(Envex.Connector.Import.check(&1, console.workloads, files, prefix) == :ok)
  end

  # ── events from the island ────────────────────────────────────────────────

  @impl true
  def handle_event("draft", %{"doc" => doc} = params, socket) do
    case Connector.save_draft(doc, params["rev"]) do
      {:ok, rev} ->
        %{dirty: dirty} = Connector.draft()
        Envex.Domains.check(Status.doc_hosts(doc))

        {:reply, %{rev: rev},
         socket |> assign(doc: doc, rev: rev, dirty: dirty, preview: nil) |> refresh()}

      # Another window changed the draft first: this editor gets that one.
      {:error, :conflict} ->
        current = Connector.draft()

        {:reply, %{conflict: true, doc: current.doc, rev: current.rev},
         socket |> assign(doc: current.doc, rev: current.rev, dirty: current.dirty) |> refresh()}

      {:error, msg} ->
        {:reply, %{error: msg}, put_flash(socket, :error, dt(msg))}
    end
  end

  def handle_event("preview", %{"doc" => doc}, socket) do
    case Connector.preview(doc) do
      {:ok, changes, problems, lost} ->
        preview = %{
          summary: Envex.SnapshotDiff.summary(changes),
          changes: Enum.map(changes, &change/1),
          problems: Enum.map(problems, & &1.message) |> Enum.uniq(),
          lost: lost
        }

        {:reply, preview, assign(socket, preview: preview)}

      {:error, msg} ->
        {:reply, %{error: msg}, socket}
    end
  end

  # Addresses that work now and would stop are applied only when the
  # dialog confirmed exactly those (checked again here: the routing may
  # have changed since the preview).
  def handle_event("apply", %{"doc" => doc} = params, socket) do
    accepted = MapSet.new(List.wrap(params["accept_lost"]))

    case Connector.preview(doc) do
      {:ok, _, _, lost} ->
        case Enum.reject(lost, &MapSet.member?(accepted, &1)) do
          [] ->
            apply_doc(doc, socket)

          _ ->
            {:reply,
             %{
               error: gettext("These addresses would stop working: confirm them first."),
               lost: lost
             }, socket}
        end

      {:error, msg} ->
        {:reply, %{error: msg}, socket}
    end
  end

  def handle_event("connect", %{"ids" => ids}, socket) when is_list(ids) do
    results = Enum.map(ids, &DockerActions.connect_to_edge/1)

    socket =
      case Enum.find(results, &match?({:error, _}, &1)) do
        nil ->
          put_flash(
            socket,
            :info,
            gettext("Connected to the edge network; Envoy can reach it now.")
          )

        {:error, msg} ->
          put_flash(socket, :error, msg)
      end

    {:noreply, socket}
  end

  @actions %{"start" => :start, "stop" => :stop, "restart" => :restart}

  def handle_event("container_action", %{"id" => id, "action" => action} = p, socket)
      when is_map_key(@actions, action) and is_binary(id) do
    case DockerActions.container(id, @actions[action], p["name"]) do
      :ok -> {:reply, %{ok: true}, socket}
      {:error, msg} -> {:reply, %{error: msg}, socket}
    end
  end

  def handle_event("logs", %{"id" => id}, socket) when is_binary(id) do
    case DockerActions.logs(id) do
      {:ok, lines} -> {:reply, %{lines: Enum.map(lines, fn {s, l} -> [s, l] end)}, socket}
      {:error, msg} -> {:reply, %{error: msg}, socket}
    end
  end

  def handle_event("stopped", %{"ref" => ref}, socket) when is_binary(ref),
    do: {:reply, %{containers: DockerActions.stopped(ref)}, socket}

  def handle_event("check_domains", %{"hosts" => hosts}, socket) when is_list(hosts) do
    Envex.Domains.check(hosts, true)
    {:noreply, socket}
  end

  # The canvas (as drawn, draft included) as a route file.
  def handle_event("export", %{"doc" => doc}, socket) do
    case Connector.check(doc) do
      {:ok, doc} ->
        today = Date.utc_today() |> Date.to_iso8601()

        {:reply,
         %{
           yaml: Envex.Connector.Export.yaml(doc, at: today),
           filename: "connector-#{today}.yaml"
         }, socket}

      {:error, msg} ->
        {:reply, %{error: msg}, socket}
    end
  end

  # Label / route-file routes drawn into the draft as blocks.
  def handle_event("import", %{"routes" => names}, socket) when is_list(names) do
    case Connector.import_routes(Enum.filter(names, &is_binary/1)) do
      {:ok, %{doc: doc, rev: rev, skipped: skipped}} ->
        {:reply, %{doc: doc, rev: rev, skipped: skipped},
         socket |> assign(doc: doc, rev: rev, dirty: true) |> refresh()}

      {:error, msg} ->
        {:reply, %{error: msg}, socket}
    end
  end

  def handle_event("versions", _params, socket) do
    versions = Connector.versions()
    {:reply, %{versions: versions}, assign(socket, versions: versions)}
  end

  def handle_event("restore", %{"version" => v}, socket) do
    case Connector.restore(v) do
      {:ok, doc} ->
        %{rev: rev} = Connector.draft()

        {:reply, %{doc: doc, rev: rev},
         socket |> assign(doc: doc, rev: rev, dirty: true) |> refresh()}

      {:error, msg} ->
        {:reply, %{error: msg}, socket}
    end
  end

  @impl true
  def handle_info({:applied, _version}, socket) do
    %{doc: doc, version: version, dirty: dirty} = Connector.draft()
    {:noreply, socket |> assign(version: version, dirty: dirty) |> assign(:doc, doc) |> refresh()}
  end

  def handle_info({:domains, _host}, socket), do: {:noreply, refresh(socket)}

  # The draft changed in another window (or through the API): show it here.
  def handle_info({:draft, rev, by}, socket) when by != self() and rev != socket.assigns.rev do
    %{doc: doc, rev: rev, dirty: dirty, version: version} = Connector.draft()

    {:noreply,
     socket
     |> assign(doc: doc, rev: rev, dirty: dirty, version: version)
     |> push_event("connector:doc", %{doc: doc, rev: rev})
     |> refresh()}
  end

  def handle_info({:draft, _rev, _by}, socket), do: {:noreply, socket}

  # Results older than a minute are checked again while the page is open.
  def handle_info(:recheck_domains, socket) do
    Envex.Domains.check(Status.doc_hosts(socket.assigns.doc))
    {:noreply, socket}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp change(%{op: op, kind: kind, name: name, detail: detail}) do
    sign = %{added: "+", removed: "−", changed: "~"}[op]
    "#{sign} #{kind} #{name}" <> if(detail, do: ": #{detail}", else: "")
  end

  # ── render ─────────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      active={:connector}
      health={@health}
      counts={@counts}
      console={@console}
      current_user={@current_user}
      title={gettext("Connector")}
      subtitle={
        gettext(
          "Draw routes: drag blocks and containers onto the canvas and connect them. Apply shows what changes in Envoy first."
        )
      }
    >
      <div
        id="connector"
        phx-hook="Connector"
        phx-update="ignore"
        data-doc={Jason.encode!(@doc)}
        data-rev={@rev}
        data-state={Jason.encode!(@view_state)}
        data-allowed={Jason.encode!(Graph.allowed_next())}
        data-t={Jason.encode!(EnvexWeb.IslandStrings.connector())}
        class="ex-connector h-[calc(100dvh-11rem)] min-h-[32rem] overflow-hidden rounded-box border border-base-300 bg-base-100"
      >
        <p data-connector-note role="status" class="p-4 text-sm text-base-content/60">
          {gettext("Loading the editor…")}
        </p>
      </div>
    </Layouts.app>
    """
  end
end
