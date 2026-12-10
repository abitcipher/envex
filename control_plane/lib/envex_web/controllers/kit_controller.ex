defmodule EnvexWeb.KitController do
  @moduledoc "A new server's kit (Servers page): one download per token, then it's gone."
  use EnvexWeb, :controller

  # It holds a server's private key: admins only.
  def show(conn, _params) when not is_map_key(conn.assigns, :current_user),
    do: send_resp(conn, 403, "")

  def show(conn, %{"token" => token, "name" => name}) do
    if Envex.Auth.can?(conn.assigns.current_user, :administer),
      do: send_kit(conn, token, name),
      else:
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(403, "Only admins can do that.\n")
  end

  defp send_kit(conn, token, name) do
    case Envex.Remote.take_archive(token) do
      {:ok, data} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_download({:binary, data},
          filename: "envex-remote-#{safe(name)}.tar.gz",
          content_type: "application/gzip"
        )

      :error ->
        conn
        |> put_flash(
          :error,
          gettext("That kit was already downloaded or has expired. Create it again.")
        )
        |> redirect(to: ~p"/servers")
    end
  end

  defp safe(name), do: String.replace(name, ~r/[^a-z0-9-]/, "")
end
