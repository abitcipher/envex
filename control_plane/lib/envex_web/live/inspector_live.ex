defmodule EnvexWeb.InspectorLive do
  use EnvexWeb, :live_view

  alias Envex.{Bridge, Console, EnvoyAdmin, History}

  @tab_keys ~w(ir envoy actual)

  defp tabs do
    [
      {"ir", gettext("Routing plan (IR)")},
      {"envoy", gettext("Envoy config (intended)")},
      {"actual", gettext("Intended vs. running")}
    ]
  end

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: gettext("Inspector"),
       tabs: tabs(),
       rendered: nil,
       rendered_gen: nil,
       actual: nil,
       actual_error: nil
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    tab = if params["tab"] in @tab_keys, do: params["tab"], else: "ir"
    {:noreply, socket |> assign(tab: tab, params: params) |> load()}
  end

  @impl true
  def handle_event("reload", _params, socket),
    do: {:noreply, socket |> assign(actual: nil) |> load()}

  # Plans, pushes and ACKs trigger a refresh. Rendered config is only
  # re-fetched when the generation changes.
  def refresh(socket), do: load(socket)

  defp load(%{assigns: %{tab: "ir"}} = socket) do
    plans = History.plans()
    gen = parse_int(socket.assigns.params["gen"])
    {selected, previous} = pick(plans, gen)
    assign(socket, plans: plans, selected: selected, previous: previous)
  end

  defp load(%{assigns: %{tab: "envoy"}} = socket) do
    socket = ensure_rendered(socket)
    assign(socket, :selected_resource, socket.assigns.params["res"])
  end

  defp load(%{assigns: %{tab: "actual"}} = socket) do
    socket = ensure_rendered(socket)
    nodes = socket.assigns.console.envoy |> Map.keys() |> Enum.sort()

    node =
      if socket.assigns.params["node"] in nodes,
        do: socket.assigns.params["node"],
        else: List.first(nodes)

    socket =
      if node && (socket.assigns.actual == nil or socket.assigns[:actual_node] != node) do
        case EnvoyAdmin.config_dump(node) do
          {:ok, dump} -> assign(socket, actual: dump, actual_error: nil, actual_node: node)
          {:error, e} -> assign(socket, actual: nil, actual_error: inspect(e), actual_node: node)
        end
      else
        socket
      end

    comparison =
      case {socket.assigns.rendered, socket.assigns.actual} do
        {{:ok, rendered}, %{} = actual} ->
          Console.compare_resources(intended_map(rendered), actual_map(actual))

        _ ->
          []
      end

    assign(socket,
      nodes: nodes,
      node: node,
      comparison: comparison,
      selected_resource: socket.assigns.params["res"]
    )
  end

  defp ensure_rendered(socket) do
    gen = socket.assigns.console.plan.generation

    if socket.assigns.rendered_gen == gen and match?({:ok, _}, socket.assigns.rendered) do
      socket
    else
      rendered =
        case Bridge.render_resources() do
          {:ok, resp} ->
            {:ok,
             Enum.map(
               resp.resources,
               &%{type: History.short(&1.type_url), name: &1.name, json: &1.json}
             )}

          {:error, e} ->
            {:error, inspect(e)}
        end

      # Envoy runs the new config shortly after the generation changes.
      assign(socket, rendered: rendered, rendered_gen: gen, actual: nil)
    end
  catch
    :exit, _ ->
      assign(socket,
        rendered: {:error, gettext("xds_server bridge not running")},
        rendered_gen: nil
      )
  end

  defp intended_map(rendered),
    do:
      Map.new(
        rendered,
        &{{&1.type, &1.name}, Console.canonical_json(Jason.decode!(&1.json), normalize: true)}
      )

  defp actual_map(dump) do
    for {type, items} <- dump,
        {name, item} <- items,
        into: %{},
        do: {{type, name}, Console.canonical_json(item, normalize: true)}
  end

  defp pick([], _), do: {nil, nil}

  defp pick(plans, gen) do
    idx = Enum.find_index(plans, &(&1.generation == gen)) || 0
    {Enum.at(plans, idx), Enum.at(plans, idx + 1)}
  end

  defp parse_int(nil), do: nil

  defp parse_int(s) do
    case Integer.parse(s) do
      {i, ""} -> i
      _ -> nil
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      active={:inspector}
      health={@health}
      counts={@counts}
      console={@console}
      current_user={@current_user}
      title={gettext("Inspector")}
      subtitle={
        gettext("Look inside every stage: plan → rendered Envoy config → what Envoy actually runs.")
      }
    >
      <nav
        aria-label={gettext("Inspector views")}
        class="mb-4 flex flex-wrap gap-1 border-b border-base-300"
      >
        <.link
          :for={{key, label} <- @tabs}
          patch={~p"/inspector?tab=#{key}"}
          aria-current={key == @tab && "page"}
          class={[
            "-mb-px border-b-2 px-3 py-2 text-sm transition-colors",
            if(key == @tab,
              do: "border-primary font-medium text-primary",
              else: "border-transparent text-base-content/70 hover:text-base-content"
            )
          ]}
        >
          {label}
        </.link>
      </nav>

      <%= case @tab do %>
        <% "ir" -> %>
          {ir_tab(assigns)}
        <% "envoy" -> %>
          {envoy_tab(assigns)}
        <% "actual" -> %>
          {actual_tab(assigns)}
      <% end %>
    </Layouts.app>
    """
  end

  defp ir_tab(assigns) do
    ~H"""
    <.panel :if={@selected == nil} id="ir-empty" title={gettext("No plan yet")}>
      <.empty icon="hero-document" title={gettext("The planner hasn't produced a generation yet")} />
    </.panel>
    <div :if={@selected} class="grid gap-4 lg:grid-cols-[14rem_1fr]">
      <.panel id="generations" title={gettext("Generations")} subtitle={gettext("Last 30 kept")}>
        <ol class="-mx-2 space-y-0.5">
          <li :for={p <- @plans}>
            <.link
              patch={~p"/inspector?tab=ir&gen=#{p.generation}"}
              aria-current={p.generation == @selected.generation && "true"}
              class={[
                "flex items-center justify-between rounded-field px-2 py-1.5 text-sm",
                if(p.generation == @selected.generation,
                  do: "bg-primary/12 text-primary",
                  else: "hover:bg-base-200"
                )
              ]}
            >
              <span class="font-mono">#{p.generation}</span>
              <span class="text-xs text-base-content/55"><.ago at={p.at} /></span>
            </.link>
          </li>
        </ol>
      </.panel>
      <.panel
        id="ir-diff"
        title={gettext("Generation %{n}", n: @selected.generation)}
        subtitle={
          gettext("fingerprint %{fp}", fp: @selected.fingerprint) <>
            " · " <>
            if(@previous,
              do: gettext("compared with #%{n}", n: @previous.generation),
              else: gettext("first generation kept")
            )
        }
      >
        <div
          id={"diff-ir-#{@selected.generation}"}
          phx-hook="JsonDiff"
          phx-update="ignore"
          data-left={if @previous, do: Console.ir_json(@previous.snapshot), else: ""}
          data-right={Console.ir_json(@selected.snapshot)}
          data-left-label={
            if @previous,
              do: gettext("generation %{n}", n: @previous.generation),
              else: gettext("nothing")
          }
          data-right-label={gettext("generation %{n}", n: @selected.generation)}
        >
        </div>
        <details class="mt-4">
          <summary class="cursor-pointer text-sm text-primary">
            {gettext("Full snapshot JSON")}
          </summary>
          <pre
            class="mt-2 max-h-[60vh] overflow-auto rounded-box bg-base-200 p-3 font-mono text-xs"
            tabindex="0"
          >{Console.ir_json(@selected.snapshot)}</pre>
        </details>
      </.panel>
    </div>
    """
  end

  defp envoy_tab(assigns) do
    ~H"""
    <%= case @rendered do %>
      <% {:error, e} -> %>
        <.panel id="render-error" title={gettext("Can't reach xds_server")}>
          <p class="text-sm text-error">{e}</p>
        </.panel>
      <% {:ok, resources} -> %>
        <% selected =
          Enum.find(resources, &("#{&1.type}/#{&1.name}" == @selected_resource)) ||
            List.first(resources) %>
        <div class="grid gap-4 lg:grid-cols-[18rem_1fr]">
          <.panel
            id="resources"
            title={ngettext("%{count} resource", "%{count} resources", length(resources))}
            subtitle={gettext("generation %{n}", n: @rendered_gen)}
          >
            <div
              :for={{type, items} <- Enum.group_by(resources, & &1.type) |> Enum.sort()}
              class="mb-3"
            >
              <h3 class="mb-1 text-xs font-semibold uppercase tracking-wide text-base-content/55">
                {type}
              </h3>
              <ul class="-mx-2">
                <li :for={r <- items}>
                  <.link
                    patch={~p"/inspector?tab=envoy&res=#{"#{r.type}/#{r.name}"}"}
                    class={[
                      "block truncate rounded-field px-2 py-1 font-mono text-[13px]",
                      if(selected == r, do: "bg-primary/12 text-primary", else: "hover:bg-base-200")
                    ]}
                  >
                    {r.name}
                  </.link>
                </li>
              </ul>
            </div>
          </.panel>
          <.panel
            :if={selected}
            id="resource-json"
            title={"#{selected.type} · #{selected.name}"}
            subtitle={gettext("As sent to Envoy (proto JSON)")}
          >
            <pre
              class="max-h-[70vh] overflow-auto rounded-box bg-base-200 p-3 font-mono text-xs"
              tabindex="0"
            >{Console.canonical_json(Jason.decode!(selected.json))}</pre>
          </.panel>
        </div>
      <% nil -> %>
        <p class="text-sm text-base-content/60">{gettext("Loading…")}</p>
    <% end %>
    """
  end

  defp actual_tab(assigns) do
    ~H"""
    <div class="mb-4 flex flex-wrap items-center gap-3">
      <span :if={@nodes == []} class="text-sm text-base-content/60">
        {gettext("No Envoy admin endpoint configured (ENVOY_ADMIN_URLS).")}
      </span>
      <.link
        :for={n <- @nodes}
        patch={~p"/inspector?tab=actual&node=#{n}"}
        class={[
          "rounded-full border px-3 py-1 font-mono text-sm",
          if(n == @node,
            do: "border-primary bg-primary/10 text-primary",
            else: "border-base-300 bg-base-100"
          )
        ]}
      >
        {n}
      </.link>
      <button
        :if={@node}
        id="reload-actual"
        phx-click="reload"
        class="ms-auto inline-flex items-center gap-1.5 rounded-field border border-base-300 bg-base-100 px-3 py-1 text-sm hover:border-primary/50"
      >
        <.icon name="hero-arrow-path-mini" class="size-4" /> {gettext("Re-read config_dump")}
      </button>
    </div>
    <.panel :if={@actual_error} id="actual-error" title={gettext("Can't read Envoy's admin API")}>
      <p class="text-sm text-error">{@actual_error}</p>
    </.panel>
    <%= if @comparison != [] do %>
      <% selected =
        Enum.find(@comparison, &("#{&1.type}/#{&1.name}" == @selected_resource)) ||
          Enum.find(@comparison, &(&1.status != :same)) || List.first(@comparison) %>
      <% differing = Enum.count(@comparison, &(&1.status != :same)) %>
      <div class="grid gap-4 lg:grid-cols-[20rem_1fr]">
        <.panel
          id="compare-list"
          title={
            if differing == 0,
              do: gettext("All %{n} in sync", n: length(@comparison)),
              else: gettext("%{n} of %{total} differ", n: differing, total: length(@comparison))
          }
        >
          <ul class="-mx-2">
            <li :for={c <- @comparison}>
              <.link
                patch={~p"/inspector?tab=actual&node=#{@node}&res=#{"#{c.type}/#{c.name}"}"}
                class={[
                  "flex items-center justify-between gap-2 rounded-field px-2 py-1 text-[13px]",
                  if(selected == c, do: "bg-primary/12", else: "hover:bg-base-200")
                ]}
              >
                <span class="truncate font-mono"><span class="text-base-content/55">{c.type}</span> {c.name}</span>
                <.pill tone={compare_tone(c.status)}>{compare_label(c.status)}</.pill>
              </.link>
            </li>
          </ul>
        </.panel>
        <.panel
          id="compare-diff"
          title={"#{selected.type} · #{selected.name}"}
          subtitle={
            gettext(
              "− intended (xds_server) · + running (Envoy config_dump) · proto defaults omitted"
            )
          }
        >
          <div
            id={"diff-#{:erlang.phash2({selected.intended, selected.actual})}"}
            phx-hook="JsonDiff"
            phx-update="ignore"
            data-left={selected.intended || ""}
            data-right={selected.actual || ""}
            data-left-label={gettext("intended")}
            data-right-label={gettext("running")}
          >
          </div>
        </.panel>
      </div>
    <% end %>
    """
  end

  defp compare_tone(:same), do: :ok
  defp compare_tone(:differs), do: :warning
  defp compare_tone(_), do: :error

  defp compare_label(:same), do: gettext("in sync")
  defp compare_label(:differs), do: gettext("differs")
  defp compare_label(:missing), do: gettext("not in Envoy")
  defp compare_label(:extra), do: gettext("only in Envoy")
end
