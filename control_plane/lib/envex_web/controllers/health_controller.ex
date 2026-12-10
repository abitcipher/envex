defmodule EnvexWeb.HealthController do
  @moduledoc """
  `GET /healthz` for uptime monitors, without sign-in: `ok` or `degraded`
  (200), `error` (503). Deliberately no details; those need sign-in or a token.
  """

  use EnvexWeb, :controller

  def show(conn, _params) do
    {status, word} =
      case Envex.Console.health(Envex.Console.state()) do
        {:ok, _} -> {200, "ok"}
        {:warning, _} -> {200, "degraded"}
        {:error, _} -> {503, "error"}
      end

    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("text/plain")
    |> send_resp(status, word <> "\n")
  end
end
