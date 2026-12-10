defmodule EnvexWeb.Router do
  use EnvexWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug EnvexWeb.Locale
    plug :fetch_live_flash
    plug :put_root_layout, html: {EnvexWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
    plug :fetch_session
  end

  # Envex.Auth: an admin session when a password is set; otherwise direct
  # (non-proxied) access only.
  pipeline :admin do
    plug EnvexWeb.Auth, :browser
  end

  pipeline :admin_api do
    plug EnvexWeb.Auth, :api
  end

  # Unauthenticated liveness for uptime monitors: one word, no details.
  # The sign-in check is asked by Envoy (edge.signin=envex) and only says
  # whether a visitor's cookie is valid.
  scope "/", EnvexWeb do
    get "/healthz", HealthController, :show
    get "/signin/check", SignInController, :check
  end

  scope "/", EnvexWeb do
    pipe_through :browser

    get "/login", SessionController, :new
    post "/login", SessionController, :create
    delete "/logout", SessionController, :delete
    get "/auth/oidc", SessionController, :oidc
    get "/auth/oidc/callback", SessionController, :oidc_callback
  end

  scope "/", EnvexWeb do
    pipe_through [:browser, :admin]

    get "/servers/kit/:token", KitController, :show

    live_session :console,
      on_mount: [EnvexWeb.Locale, {EnvexWeb.Auth, :require_user}, EnvexWeb.ConsoleHook] do
      live "/", OverviewLive
      live "/routes", RoutesLive
      live "/connector", ConnectorLive
      live "/policies", PoliciesLive
      live "/services", ServicesLive
      live "/requests", RequestsLive
      live "/proxies", ProxiesLive
      live "/servers", ServersLive
      live "/timeline", TimelineLive
      live "/inspector", InspectorLive
      live "/tester", TesterLive
      live "/certificates", CertificatesLive
      live "/settings", SettingsLive
    end
  end

  scope "/api/v1", EnvexWeb.Api do
    pipe_through [:api, :admin_api]

    get "/status", V1Controller, :status
    get "/routes", V1Controller, :routes
    get "/services", V1Controller, :services
    get "/nodes", V1Controller, :nodes
    get "/timeline", V1Controller, :timeline
    get "/certificates", V1Controller, :certificates
    get "/traffic", V1Controller, :traffic
  end

  # Other scopes may use custom stacks.
  # scope "/api", EnvexWeb do
  #   pipe_through :api
  # end

  # Enable LiveDashboard in development
  if Application.compile_env(:envex, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through [:browser, :admin]

      live_dashboard "/dashboard", metrics: EnvexWeb.Telemetry
    end
  end
end
