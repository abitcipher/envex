defmodule EnvexWeb.Auth do
  @moduledoc """
  Guards the console: a plug for HTTP (`plug EnvexWeb.Auth, :browser | :api`)
  and an `on_mount` hook for LiveViews (`{EnvexWeb.Auth, :require_user}`).
  Both assign `:current_user` (`%Envex.Auth.User{}`, or `nil` with auth off).

  * Auth on (an admin password or users, `Envex.Auth.enabled?/0`): a valid
    session is required everywhere.
  * `/api/v1` also accepts `Authorization: Bearer <token>` (`Envex.Tokens`),
    in both modes, and through Envoy.
  * Auth off: requests that came through a proxy (Envoy sets
    `x-forwarded-for`) are refused. Direct access (SSH tunnel to the
    loopback port) still works. So publishing the console route without a
    password exposes nothing.
  """

  use Gettext, backend: EnvexWeb.Gettext

  import Plug.Conn
  import Phoenix.Controller

  alias Envex.Auth

  @behaviour Plug

  @impl Plug
  def init(mode) when mode in [:browser, :api], do: mode

  @impl Plug
  def call(conn, :api) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token | _] ->
        case Envex.Tokens.verify(String.trim(token)) do
          {:ok, meta} ->
            assign(conn, :api_token, meta.id)

          :error ->
            conn |> put_status(401) |> json(%{error: "invalid or revoked token"}) |> halt()
        end

      _ ->
        check(conn, :api)
    end
  end

  def call(conn, mode), do: check(conn, mode)

  defp check(conn, mode) do
    cond do
      not Auth.enabled?() and proxied?(conn) ->
        refuse_unconfigured(conn, mode)

      not Auth.enabled?() ->
        assign(conn, :current_user, nil)

      match?({:ok, _}, Auth.current_user(get_session(conn))) ->
        {:ok, user} = Auth.current_user(get_session(conn))
        assign(conn, :current_user, user)

      mode == :api ->
        conn |> put_status(401) |> json(%{error: "sign in or send an API token"}) |> halt()

      true ->
        conn |> redirect(to: login_path(conn)) |> halt()
    end
  end

  defp login_path(%{method: "GET", request_path: path, query_string: qs}) when path != "/" do
    return_to = if qs == "", do: path, else: path <> "?" <> qs
    "/login?" <> URI.encode_query(return_to: return_to)
  end

  defp login_path(_), do: "/login"

  defp refuse_unconfigured(conn, mode) do
    msg =
      "The envex console has no password, so it only answers direct (loopback) access. " <>
        "Set ENVEX_ADMIN_PASSWORD_HASH (just admin-password) to use it through Envoy."

    conn =
      if mode == :api,
        do: conn |> put_status(403) |> json(%{error: msg}),
        else: conn |> put_resp_content_type("text/plain") |> send_resp(403, msg)

    halt(conn)
  end

  @doc """
  LiveView guard: checks the session on every (re)connect, and again
  whenever users change (`{:users, list}`), so a disabled user, or one whose
  password or role changed, is signed out of open pages at once. The latest
  list is kept in `@users` for views that set that assign.
  """
  def on_mount(:require_user, _params, session, socket) do
    case {Auth.enabled?(), Auth.current_user(session)} do
      {false, _} ->
        {:cont, socket |> Phoenix.Component.assign(:current_user, nil) |> assign_can()}

      {true, {:ok, user}} ->
        if Phoenix.LiveView.connected?(socket), do: Envex.Users.subscribe()

        socket =
          socket
          |> Phoenix.Component.assign(:current_user, user)
          |> assign_can()
          |> Phoenix.LiveView.attach_hook(:users_changed, :handle_info, &users_changed/2)
          |> Phoenix.LiveView.attach_hook(:authorize, :handle_event, &authorize/3)

        {:cont, socket}

      {true, :error} ->
        {:halt, Phoenix.LiveView.redirect(socket, to: "/login")}
    end
  end

  # What the signed-in user may do, for templates: `@can.operate`, `@can.administer`.
  defp assign_can(socket) do
    user = socket.assigns.current_user

    Phoenix.Component.assign(socket, :can, %{
      operate: Auth.can?(user, :operate),
      administer: Auth.can?(user, :administer)
    })
  end

  @doc """
  Checks every LiveView event against the role. A view lists the events
  that need more than viewing in `permission/1` (`:operate` or
  `:administer`); anything else is `:view`. A refused event gets an error
  flash, and `%{error: …}` as its reply (the Connector awaits replies).
  """
  def authorize(event, _params, socket) do
    needed =
      if function_exported?(socket.view, :permission, 1),
        do: socket.view.permission(event),
        else: :view

    if Auth.can?(socket.assigns.current_user, needed) do
      {:cont, socket}
    else
      msg = refusal(needed)
      {:halt, %{error: msg}, Phoenix.LiveView.put_flash(socket, :error, msg)}
    end
  end

  defp refusal(:administer), do: gettext("Only admins can do that.")
  defp refusal(_), do: gettext("Your role can only view. Operators and admins can change this.")

  defp users_changed({:users, list}, socket) do
    case Auth.recheck(socket.assigns.current_user) do
      {:ok, user} ->
        socket = socket |> Phoenix.Component.assign(:current_user, user) |> assign_can()

        socket =
          if Map.has_key?(socket.assigns, :users),
            do: Phoenix.Component.assign(socket, :users, list),
            else: socket

        {:halt, socket}

      :error ->
        {:halt, Phoenix.LiveView.redirect(socket, to: "/login")}
    end
  end

  defp users_changed(_msg, socket), do: {:cont, socket}

  @doc "Came through a proxy (Envoy always sets x-forwarded-for)."
  def proxied?(conn), do: get_req_header(conn, "x-forwarded-for") != []

  @doc """
  The client's address for throttling. Behind Envoy that is the last
  x-forwarded-for entry: Envoy appends the address it saw, which a client
  can't forge (`use_remote_address`).
  """
  def client_id(conn) do
    case get_req_header(conn, "x-forwarded-for") do
      [] ->
        conn.remote_ip |> :inet.ntoa() |> to_string()

      values ->
        values |> List.last() |> String.split(",") |> List.last() |> String.trim()
    end
  end

  @doc "Only same-site paths are allowed after sign-in (no open redirect)."
  def safe_return_to("/" <> rest = path) do
    if String.starts_with?(rest, ["/", "\\"]), do: "/", else: path
  end

  def safe_return_to(_), do: "/"
end
