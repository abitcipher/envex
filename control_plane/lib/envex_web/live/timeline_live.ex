defmodule EnvexWeb.TimelineLive do
  use EnvexWeb, :live_view

  alias Envex.Console
  import EnvexWeb.OverviewLive, only: [level_status: 1]

  @filter_keys ~w(all changes dataplane problems)

  defp filters do
    [
      {"all", gettext("Everything")},
      {"changes", gettext("Routing changes")},
      {"dataplane", gettext("Pushes & ACKs")},
      {"problems", gettext("Problems")}
    ]
  end

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, page_title: gettext("Timeline"), filters: filters(), only: "all")}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    only = if params["only"] in @filter_keys, do: params["only"], else: "all"
    {:noreply, socket |> assign(:only, only) |> refresh()}
  end

  def refresh(socket) do
    entries = Console.timeline(300) |> Enum.filter(&keep?(&1, socket.assigns.only))
    socket |> assign(:count, length(entries)) |> stream(:entries, entries, reset: true)
  end

  defp keep?(_e, "all"), do: true
  defp keep?(e, "changes"), do: e.kind in [:plan, :docker]
  defp keep?(e, "dataplane"), do: e.kind in [:push, :ack, :nack, :node, :xds]
  defp keep?(e, "problems"), do: e.level != :info

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      active={:timeline}
      health={@health}
      counts={@counts}
      console={@console}
      current_user={@current_user}
      title={gettext("Timeline")}
      subtitle={gettext("What changed, what was pushed, and what each Envoy said. Newest first.")}
    >
      <nav aria-label={gettext("Filter timeline")} class="mb-4 flex flex-wrap gap-2">
        <.link
          :for={{key, label} <- @filters}
          patch={~p"/timeline?only=#{key}"}
          aria-current={key == @only && "page"}
          class={[
            "rounded-full border px-3 py-1 text-sm transition-colors",
            if(key == @only,
              do: "border-primary bg-primary/10 text-primary",
              else: "border-base-300 bg-base-100 hover:border-primary/50"
            )
          ]}
        >
          {label}
        </.link>
      </nav>

      <.panel
        id="timeline-panel"
        title={ngettext("%{count} event", "%{count} events", @count)}
        subtitle={gettext("Kept in memory: the last 500 events")}
      >
        <.empty :if={@count == 0} icon="hero-clock" title={gettext("No events match")} />
        <ol id="entries" phx-update="stream" class="relative space-y-0">
          <li
            :for={{dom_id, e} <- @streams.entries}
            id={dom_id}
            class="grid grid-cols-[auto_1fr_auto] gap-x-3 border-b border-base-300 py-2.5 last:border-0"
          >
            <.status status={level_status(e.level)} label="" class="mt-1.5" />
            <div class="min-w-0 text-sm">
              <p class="font-medium">{dt(e.title)}</p>
              <p :if={e.detail} class="break-words text-xs text-base-content/65">{dt(e.detail)}</p>
              <details :if={e.changes != []} class="mt-1">
                <summary class="cursor-pointer text-xs text-primary">
                  {ngettext("%{count} change", "%{count} changes", length(e.changes))}
                </summary>
                <ul class="mt-1 space-y-0.5 font-mono text-xs">
                  <li :for={c <- e.changes} class={change_class(c.op)}>
                    {change_sign(c.op)} {c.kind} {c.name}<span
                      :if={c.detail}
                      class="text-base-content/55"
                    > ({c.detail})</span>
                  </li>
                </ul>
              </details>
            </div>
            <span class="text-xs text-base-content/55"><.ago at={e.at} /></span>
          </li>
        </ol>
      </.panel>
    </Layouts.app>
    """
  end

  defp change_sign(:added), do: "+"
  defp change_sign(:removed), do: "−"
  defp change_sign(:changed), do: "~"
  defp change_class(:added), do: "text-success"
  defp change_class(:removed), do: "text-error"
  defp change_class(_), do: "text-warning"
end
