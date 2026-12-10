defmodule EnvexWeb.Locale do
  @moduledoc """
  Picks the console language for each browser request: the `envex_locale`
  cookie (set from the Settings page), else the browser's
  `Accept-Language`, else English. It sets the Gettext locale for this
  process and keeps the result in the session, where `on_mount/4` reads
  it for LiveViews (which run in their own process).
  """

  @behaviour Plug
  import Plug.Conn

  alias Envex.Locales

  @cookie "envex_locale"

  def cookie, do: @cookie

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    conn = fetch_cookies(conn)
    chosen = Map.get(conn.req_cookies, @cookie)
    chosen = if Locales.known?(chosen), do: chosen, else: nil

    locale =
      chosen ||
        conn
        |> get_req_header("accept-language")
        |> List.first()
        |> Locales.from_accept_language() ||
        Locales.default()

    Gettext.put_locale(EnvexWeb.Gettext, locale)

    conn
    |> assign(:locale, locale)
    |> put_changed("locale", locale)
    |> put_changed("locale_choice", chosen || "auto")
  end

  # Writing the session re-sends its cookie: only when the value changed.
  defp put_changed(conn, key, value) do
    if get_session(conn, key) == value, do: conn, else: put_session(conn, key, value)
  end

  @doc "LiveView: the locale chosen for this browser (see `call/2`)."
  def on_mount(:default, _params, session, socket) do
    locale = if Locales.known?(session["locale"]), do: session["locale"], else: Locales.default()
    Gettext.put_locale(EnvexWeb.Gettext, locale)

    {:cont,
     Phoenix.Component.assign(socket,
       locale: locale,
       locale_choice: session["locale_choice"] || "auto"
     )}
  end
end
