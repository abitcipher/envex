defmodule EnvexWeb.Api.V1Controller do
  @moduledoc """
  Read-only JSON API (`/api/v1`): the same read model the console renders,
  for scripts, a CLI, or another UI.
  """

  use EnvexWeb, :controller

  alias Envex.Console

  def status(conn, _params) do
    state = Console.state()
    {level, message} = Console.health(state)

    json(conn, %{
      health: %{level: level, message: message},
      generation: state.plan.generation,
      fingerprint: state.plan.fingerprint,
      waiting_for: state.plan.waiting_for,
      xds_server: state.bridge.server,
      applied: state.bridge.applied,
      counts: Console.counts(state),
      diagnostics: state.plan.diagnostics
    })
  end

  @doc "Traffic over the last minute, as Envoy pushed it (see Envex.Telemetry)."
  def traffic(conn, _params) do
    t = Envex.Telemetry.summary()

    json(conn, %{
      window_s: 60,
      totals: t.totals,
      routes: t.routes,
      services: t.services,
      links:
        for({{route, service}, f} <- t.links, do: Map.merge(f, %{route: route, service: service}))
    })
  end

  @doc "Certificate state per host. Metadata only: never key material."
  def certificates(conn, _params) do
    rows =
      for c <- Console.certificates(Console.state()) do
        %{
          host: c.host,
          status: c.phase,
          wanted: c.wanted,
          not_after: c.cert && c.cert.not_after,
          issuer: c.cert && c.cert.issuer,
          serial: c.cert && c.cert.serial,
          error: c.failure && c.failure.reason,
          attempts: c.failure && c.failure.attempts
        }
      end

    json(conn, %{acme: Console.acme().kind, certificates: rows})
  end

  def routes(conn, _params), do: json(conn, %{routes: Console.routes(Console.state())})

  def services(conn, _params) do
    state = Console.state()
    json(conn, %{services: Console.services(state), unrouted: Console.unrouted(state)})
  end

  def nodes(conn, _params) do
    nodes =
      for n <- Console.nodes(Console.state()) do
        %{n | types: Enum.map(n.types, &Map.update!(&1, :status, fn s -> s end))}
      end

    json(conn, %{nodes: nodes})
  end

  def timeline(conn, params) do
    limit =
      params
      |> Map.get("limit", "100")
      |> Integer.parse()
      |> then(fn
        {n, _} -> n
        :error -> 100
      end)
      |> min(500)
      |> max(1)

    json(conn, %{entries: Console.timeline(limit)})
  end
end
