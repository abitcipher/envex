defmodule EnvexWeb.RequestsLive do
  @moduledoc """
  Live request log: requests Envoy reports over its gRPC access log
  (sampled: at most #{100} per second reach the console), newest first.
  Held in memory only (`Envex.Telemetry`); paths carry no query string.
  """

  use EnvexWeb, :live_view

  alias Envex.Telemetry

  @rows 200
  defp classes do
    [
      {gettext("Any status"), ""},
      {"2xx", "2"},
      {"3xx", "3"},
      {"4xx", "4"},
      {"5xx", "5"},
      {gettext("No response"), "0"}
    ]
  end

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Telemetry.subscribe_requests()

    {:ok,
     socket
     |> assign(
       page_title: gettext("Requests"),
       paused: false,
       missed: 0,
       filters: %{"q" => "", "status" => ""},
       form: to_form(%{"q" => "", "status" => ""}, as: :f),
       classes: classes()
     )
     |> reload()}
  end

  @impl true
  def handle_event("filter", %{"f" => f}, socket) do
    filters = %{"q" => String.slice(f["q"] || "", 0, 200), "status" => f["status"] || ""}
    {:noreply, socket |> assign(filters: filters, form: to_form(filters, as: :f)) |> reload()}
  end

  def handle_event("pause", _params, socket),
    do: {:noreply, assign(socket, paused: true, missed: 0)}

  def handle_event("resume", _params, socket),
    do: {:noreply, socket |> assign(paused: false, missed: 0) |> reload()}

  @impl true
  def handle_info({:requests, samples}, %{assigns: %{paused: true}} = socket),
    do: {:noreply, assign(socket, :missed, socket.assigns.missed + length(samples))}

  def handle_info({:requests, samples}, socket) do
    socket =
      samples
      |> Enum.filter(&matches?(&1, socket.assigns.filters))
      |> Enum.reduce(socket, &stream_insert(&2, :requests, &1, at: 0, limit: @rows))

    {:noreply, assign(socket, :empty?, socket.assigns.empty? and samples == [])}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp reload(socket) do
    rows =
      Telemetry.requests()
      |> Enum.filter(&matches?(&1, socket.assigns.filters))
      |> Enum.take(@rows)

    socket
    |> assign(:empty?, Telemetry.requests() == [])
    |> stream(:requests, rows, reset: true, limit: @rows)
  end

  @doc false
  def matches?(r, %{"q" => q, "status" => status}) do
    status_ok? = status == "" or Integer.to_string(div(r.status, 100)) == status
    q = q |> String.trim() |> String.downcase()

    status_ok? and
      (q == "" or
         Enum.any?(
           [r.host, r.path, r.route, r.service, r.method],
           &String.contains?(String.downcase(&1), q)
         ))
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      active={:requests}
      health={@health}
      counts={@counts}
      console={@console}
      current_user={@current_user}
      title={gettext("Requests")}
      subtitle={gettext("Live, as Envoy reports them. In memory only; query strings are never kept.")}
    >
      <:actions>
        <.form
          for={@form}
          id="request-filter"
          phx-change="filter"
          phx-submit="filter"
          class="flex flex-wrap items-center gap-2"
        >
          <label for="request-filter-q" class="sr-only">
            {gettext("Filter by host, path, route or service")}
          </label>
          <input
            id="request-filter-q"
            type="search"
            name={@form[:q].name}
            value={@form[:q].value}
            placeholder={gettext("Host, path, route, service…")}
            phx-debounce="150"
            autocomplete="off"
            class="w-56 rounded-field border border-base-300 bg-base-100 px-3 py-1.5 text-sm placeholder:text-base-content/45 focus:border-primary focus:outline-none"
          />
          <label for="request-filter-status" class="sr-only">{gettext("Status")}</label>
          <select
            id="request-filter-status"
            name={@form[:status].name}
            class="rounded-field border border-base-300 bg-base-100 px-2 py-1.5 text-sm focus:border-primary focus:outline-none"
          >
            {Phoenix.HTML.Form.options_for_select(@classes, @form[:status].value)}
          </select>
        </.form>
        <button
          :if={!@paused}
          id="pause"
          type="button"
          phx-click="pause"
          class="inline-flex items-center gap-1 rounded-field border border-base-300 bg-base-100 px-3 py-1.5 text-sm hover:border-primary/50"
        >
          <.icon name="hero-pause-mini" class="size-4" /> {gettext("Pause")}
        </button>
        <button
          :if={@paused}
          id="resume"
          type="button"
          phx-click="resume"
          class="inline-flex items-center gap-1 rounded-field bg-primary px-3 py-1.5 text-sm font-medium text-primary-content hover:bg-primary/90"
        >
          <.icon name="hero-play-mini" class="size-4" /> {gettext("Resume")}
        </button>
      </:actions>

      <p id="request-status" class="mb-2 text-xs text-base-content/60" role="status">
        <%= cond do %>
          <% @paused -> %>
            {ngettext(
              "Paused · %{count} new request not shown",
              "Paused · %{count} new requests not shown",
              @missed
            )}
          <% true -> %>
            {gettext(
              "Live · newest first · up to %{rows} rows · sampled to at most %{rate} per second",
              rows: 200,
              rate: 100
            )}
        <% end %>
      </p>

      <.panel :if={@empty?} id="requests-empty" title={gettext("No requests yet")}>
        <.empty icon="hero-queue-list" title={gettext("Waiting for traffic")}>
          {gettext("Requests appear here as Envoy handles them.")}
        </.empty>
      </.panel>

      <div
        :if={!@empty?}
        class="ex-table-wrap bg-base-100"
        tabindex="0"
        role="region"
        aria-labelledby="requests-caption"
      >
        <table class="ex-table">
          <caption id="requests-caption" class="sr-only">
            {gettext("Recent requests, newest first")}
          </caption>
          <thead>
            <tr>
              <th scope="col">{gettext("Time (UTC)")}</th>
              <th scope="col">{gettext("Request")}</th>
              <th scope="col">{gettext("Status")}</th>
              <th scope="col" class="text-end">{gettext("Duration")}</th>
              <th scope="col">{gettext("Route → service")}</th>
              <th scope="col">{gettext("Upstream")}</th>
              <th scope="col">{gettext("Client")}</th>
            </tr>
          </thead>
          <tbody id="requests" phx-update="stream">
            <tr :for={{dom_id, r} <- @streams.requests} id={dom_id}>
              <td
                data-label={gettext("Time")}
                class="whitespace-nowrap font-mono text-xs tabular-nums"
              >
                {time(r.at)}
              </td>
              <th scope="row" class="font-mono text-[13px] font-normal">
                <span class="font-semibold">{r.method}</span>
                <span class="text-base-content/70">{r.host}</span><span class="[overflow-wrap:anywhere]">{r.path}</span>
                <span :if={r.protocol != ""} class="ms-1 text-xs text-base-content/45">{r.protocol}</span>
              </th>
              <td data-label={gettext("Status")} class="whitespace-nowrap">
                <.pill tone={status_tone(r.status)}>
                  {if r.status == 0, do: gettext("no response"), else: r.status}
                </.pill>
                <abbr
                  :if={r.flags != ""}
                  title={gettext("Envoy response flags: %{flags}", flags: r.flags)}
                  class="ms-1 font-mono text-xs text-warning no-underline"
                >{r.flags}</abbr>
              </td>
              <td data-label={gettext("Duration")} class="text-end tabular-nums">
                {ms(r.duration_ms)}
              </td>
              <td data-label={gettext("Route")} class="font-mono text-xs">
                <span :if={r.route == ""} class="text-base-content/45">{gettext("no route")}</span>
                <span :if={r.route != ""}>{r.route}</span><span
                  :if={r.service != ""}
                  class="text-base-content/60"
                > → {r.service}</span>
              </td>
              <td data-label={gettext("Upstream")} class="font-mono text-xs text-base-content/70">
                {if r.upstream == "", do: "—", else: r.upstream}
              </td>
              <td data-label={gettext("Client")} class="font-mono text-xs text-base-content/70">
                {r.client}
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </Layouts.app>
    """
  end

  defp time(ms) when is_integer(ms) and ms > 0,
    do:
      ms
      |> DateTime.from_unix!(:millisecond)
      |> Calendar.strftime("%H:%M:%S.%f")
      |> String.slice(0, 12)

  defp time(_), do: "—"

  defp status_tone(s) when s >= 500, do: :error
  defp status_tone(s) when s >= 400, do: :warning
  defp status_tone(s) when s >= 300, do: :info
  defp status_tone(s) when s >= 200, do: :ok
  defp status_tone(_), do: :neutral
end
