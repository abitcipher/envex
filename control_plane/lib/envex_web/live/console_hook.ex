defmodule EnvexWeb.ConsoleHook do
  @moduledoc """
  `on_mount` hook shared by every console LiveView.

  Subscribes to every envex topic and merges bursts of updates (for example a
  push followed by ACKs from every Envoy) into one refresh per
  `@throttle_ms`. On refresh it reloads `Envex.Console.state/0`, updates the
  shell assigns (`@console`, `@health`, `@counts`), then calls the view's
  optional `refresh/1`.

  Traffic (`{:traffic, summary}`, once a second while there is traffic) is
  only assigned as `@traffic` (change tracking re-renders just what uses
  it), then the view's optional `traffic/1` runs (for streamed rows).
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView

  alias Envex.Console

  @throttle_ms 150
  @topics [
    Envex.Planner,
    Envex.Bridge,
    Envex.History,
    Envex.EnvoyAdmin,
    Envex.Store,
    Envex.Certs,
    Envex.Telemetry
  ]

  def on_mount(:default, _params, _session, socket) do
    if connected?(socket), do: Enum.each(@topics, & &1.subscribe())

    # Browser preferences arrive as connect params (see app.js); before the
    # socket connects, defaults apply. Envex.Settings validates them.
    prefs =
      if connected?(socket),
        do: Envex.Settings.cast(get_connect_params(socket)["prefs"]),
        else: Envex.Settings.defaults()

    # The language lives in a cookie (EnvexWeb.Locale), not in localStorage.
    prefs = Map.put(prefs, "language", socket.assigns[:locale_choice] || "auto")

    socket =
      socket
      |> assign(:prefs, prefs)
      |> assign(:refresh_timer, nil)
      |> assign(:traffic, Envex.Telemetry.summary())
      |> load()
      |> attach_hook(:console_refresh, :handle_info, &handle_info/2)

    {:cont, socket}
  end

  defp handle_info(:console_refresh, socket) do
    socket = socket |> assign(:refresh_timer, nil) |> load()

    socket =
      if function_exported?(socket.view, :refresh, 1),
        do: socket.view.refresh(socket),
        else: socket

    {:halt, socket}
  end

  defp handle_info({:traffic, summary}, socket) do
    socket = assign(socket, :traffic, summary)

    socket =
      if function_exported?(socket.view, :traffic, 1),
        do: socket.view.traffic(socket),
        else: socket

    {:halt, socket}
  end

  defp handle_info(msg, socket) do
    if update?(msg) do
      {:halt, schedule(socket)}
    else
      {:cont, socket}
    end
  end

  defp update?({:plan, _}), do: true
  defp update?({:event, _}), do: true
  defp update?(:status), do: true
  defp update?({:timeline, _}), do: true
  defp update?({:envoy_admin, _}), do: true
  defp update?({:workloads_changed, _, _}), do: true
  defp update?({:certs, _}), do: true
  defp update?({:envoy_nodes, _}), do: true
  defp update?(_), do: false

  defp schedule(%{assigns: %{refresh_timer: nil}} = socket) do
    assign(socket, :refresh_timer, Process.send_after(self(), :console_refresh, @throttle_ms))
  end

  defp schedule(socket), do: socket

  defp load(socket) do
    state = Console.state()

    socket
    |> assign(:console, state)
    |> assign(:health, Console.health(state))
    |> assign(:counts, Console.counts(state))
  end
end
