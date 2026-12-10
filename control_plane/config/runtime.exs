import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/envex start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :envex, EnvexWeb.Endpoint, server: true
end

config :envex, EnvexWeb.Endpoint, http: [port: String.to_integer(System.get_env("PORT", "4000"))]

# ── envex core ───────────────────────────────────────────────────────────────
# Every setting comes from the environment so one release runs anywhere.
if config_env() != :test do
  # Compose passes unset variables as "" (`${VAR:-}`): treat that as unset.
  env_or_nil = fn name -> if (v = System.get_env(name)) in [nil, ""], do: nil, else: v end

  config :envex, :core,
    label_prefix: System.get_env("ENVEX_LABEL_PREFIX", "edge."),
    edge_network: System.get_env("ENVEX_EDGE_NETWORK", "envex_edge"),
    # Listener port *inside* the Envoy container (compose maps 80 → 8080).
    # The HTTPS listener opens once the first certificate exists.
    entrypoints: [
      %{name: "web", port: String.to_integer(System.get_env("ENVEX_WEB_PORT", "8080"))},
      %{
        name: "websecure",
        port: String.to_integer(System.get_env("ENVEX_WEBSECURE_PORT", "8443")),
        protocol: :https
      }
    ],
    debounce_ms: String.to_integer(System.get_env("ENVEX_DEBOUNCE_MS", "150")),
    # The Planner waits for each provider's first listing.
    providers:
      if(System.get_env("ENVEX_DOCKER", "true") == "false", do: [], else: [:docker]) ++
        [:connector] ++
        if(env_or_nil.("ENVEX_FILE_DIR"), do: [:file], else: []) ++
        if(System.get_env("ENVEX_KUBERNETES") == "true", do: [:kubernetes], else: [])

  # Routes from Ingresses (Envex.Providers.Kubernetes); off unless
  # ENVEX_KUBERNETES=true. In the cluster it uses the pod's service account;
  # elsewhere a kubeconfig.
  config :envex, Envex.Providers.Kubernetes,
    enabled: System.get_env("ENVEX_KUBERNETES") == "true",
    kubeconfig: env_or_nil.("ENVEX_KUBECONFIG"),
    class: System.get_env("ENVEX_INGRESS_CLASS", "envex"),
    # Also route Ingresses without any class (envex is the default class).
    default_class: System.get_env("ENVEX_INGRESS_DEFAULT") == "true",
    # Certificates from the TLS Secrets Ingresses name (needs read access to
    # Secrets); otherwise ACME.
    secrets: System.get_env("ENVEX_INGRESS_SECRETS") == "true",
    # Written into each Ingress's status (needs patch on ingresses/status).
    status_addresses:
      (env_or_nil.("ENVEX_INGRESS_ADDRESS") || "") |> String.split(~r/[\s,]+/, trim: true),
    # Gateway API (HTTPRoutes of Gateways whose GatewayClass names this
    # controller), when its CRDs are installed; ENVEX_GATEWAY_API=false: off.
    gateway: System.get_env("ENVEX_GATEWAY_API") != "false",
    controller: System.get_env("ENVEX_GATEWAY_CONTROLLER", "envex.io/gateway-controller"),
    # Conditions on our GatewayClasses, Gateways and HTTPRoutes (needs patch
    # on their status); ENVEX_GATEWAY_STATUS=false: never written.
    gateway_status: System.get_env("ENVEX_GATEWAY_STATUS") != "false"

  # Routes to backends outside Docker (Envex.Providers.File); off when unset.
  config :envex, Envex.Providers.File, dir: env_or_nil.("ENVEX_FILE_DIR")

  # This server's public addresses, for domain checks (Envex.Domains). Unset:
  # whatever the console's host name resolves to.
  config :envex, Envex.Domains,
    public_ips:
      (env_or_nil.("ENVEX_PUBLIC_IPS") || "")
      |> String.split(~r/[\s,]+/, trim: true),
    infer_from: System.get_env("PHX_HOST")

  # Host ports published for TCP routes (Envex.TcpPorts).
  config :envex, Envex.TcpPorts, ports: env_or_nil.("ENVEX_TCP_PORTS")
  config :envex, Envex.UdpPorts, ports: env_or_nil.("ENVEX_UDP_PORTS")

  # Routes drawn in the Connector (draft and applied versions).
  config :envex, Envex.Connector,
    dir: Path.join(System.get_env("ENVEX_DATA_DIR", "/var/lib/envex/data"), "connector")

  # Docker changes from the console (Envex.DockerActions); off when unset.
  config :envex, Envex.DockerActions, host: env_or_nil.("ENVEX_DOCKER_WRITE_HOST")

  config :envex, Envex.Providers.Docker,
    host: System.get_env("DOCKER_HOST", "unix:///var/run/docker.sock"),
    resync_ms: String.to_integer(System.get_env("ENVEX_RESYNC_MS", "30000"))

  config :envex, Envex.Bridge, target: System.get_env("ENVEX_XDS_CONTROL", "127.0.0.1:18001")

  # Envoy admin APIs the console reads (read-only): "node-id=url,...".
  config :envex, Envex.EnvoyAdmin,
    urls: System.get_env("ENVOY_ADMIN_URLS", "envoy-edge-1=http://127.0.0.1:9901")

  # Default topology view: "interactive" (React Flow) or "classic" (plain SVG,
  # no React). Each browser can override it on /settings; classic is also the
  # automatic fallback. Every option is listed in Envex.Settings.
  config :envex,
         :topology_mode,
         if(System.get_env("ENVEX_UI_TOPOLOGY") == "classic", do: "classic", else: "interactive")

  # Where the route tester sends probe requests (an Envoy HTTP listener).
  probe_url = System.get_env("ENVEX_PROBE_URL", "http://127.0.0.1:80")
  config :envex, :probe_url, probe_url

  # Certificates for `edge.tls=true` routes. ACME is on when a directory URL
  # is set, e.g. Let's Encrypt staging first:
  #   https://acme-staging-v02.api.letsencrypt.org/directory
  # then production: https://acme-v02.api.letsencrypt.org/directory
  # The certs dir is shared read-only with Envoy (same path in both).

  # Console sign-in (one admin). No hash = auth off: only direct access
  # (SSH tunnel), never through Envoy. `just admin-password` makes a hash.
  config :envex, Envex.Auth,
    username: env_or_nil.("ENVEX_ADMIN_USER") || "admin",
    password_hash: env_or_nil.("ENVEX_ADMIN_PASSWORD_HASH")

  # Single sign-on (OpenID Connect), next to passwords. ENVEX_OIDC_ROLES maps
  # the provider's groups to roles: "envex-admins=admin,ops=operator".
  config :envex, Envex.OIDC,
    issuer: env_or_nil.("ENVEX_OIDC_ISSUER"),
    client_id: env_or_nil.("ENVEX_OIDC_CLIENT_ID"),
    client_secret: env_or_nil.("ENVEX_OIDC_CLIENT_SECRET"),
    roles: env_or_nil.("ENVEX_OIDC_ROLES"),
    name: env_or_nil.("ENVEX_OIDC_NAME"),
    groups_claim: env_or_nil.("ENVEX_OIDC_GROUPS_CLAIM"),
    scopes: env_or_nil.("ENVEX_OIDC_SCOPES")

  # envex sign-in for apps (edge.signin=envex): the cookie covers the whole
  # domain, and visitors sign in on the public console.
  config :envex, Envex.SignIn,
    cookie_domain:
      env_or_nil.("ENVEX_SIGNIN_COOKIE_DOMAIN") || env_or_nil.("ENVEX_DOMAIN") || "localhost",
    console_url:
      env_or_nil.("ENVEX_SIGNIN_CONSOLE_URL") ||
        "https://" <> (System.get_env("PHX_HOST") || "localhost"),
    check_url: env_or_nil.("ENVEX_SIGNIN_CHECK_URL") || "http://control_plane:4000/signin/check"

  # Private state (API tokens), on a volume Envoy can't read.
  config :envex, Envex.Tokens,
    file: Path.join(System.get_env("ENVEX_DATA_DIR", "/var/lib/envex/data"), "tokens.json")

  config :envex, Envex.Users,
    file: Path.join(System.get_env("ENVEX_DATA_DIR", "/var/lib/envex/data"), "users.json")

  config :envex, Envex.Certs,
    dir: System.get_env("ENVEX_CERTS_DIR", "/var/lib/envex/certs"),
    # Envoy's group for the files written there, where the directory isn't
    # setgid with it already (the Helm chart's volume).
    gid:
      (case Integer.parse(System.get_env("ENVEX_CERTS_GID", "")) do
         {n, ""} -> n
         _ -> nil
       end),
    directory: env_or_nil.("ENVEX_ACME_DIRECTORY"),
    email: env_or_nil.("ENVEX_ACME_EMAIL"),
    # Trust a private ACME CA (tests with Pebble); unset = system CAs.
    cacertfile: env_or_nil.("ENVEX_ACME_CA_CERTFILE"),
    probe_url: probe_url
end

if config_env() == :dev do
  # Reload browser tabs when matching files change.
  config :envex, EnvexWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        # Static assets, except user uploads
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$"E,
        # Router, Controllers, LiveViews and LiveComponents
        ~r"lib/envex_web/router\.ex$"E,
        ~r"lib/envex_web/(controllers|live|components)/.*\.(ex|heex)$"E
      ]
    ]
end

if config_env() == :prod do
  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  config :envex, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :envex, EnvexWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      # ENVEX_LISTEN=loopback: only this host/pod (Kubernetes without a
      # public console: kubectl port-forward still reaches it).
      ip:
        if(System.get_env("ENVEX_LISTEN") == "loopback",
          do: {127, 0, 0, 1},
          else: {0, 0, 0, 0, 0, 0, 0, 0}
        )
    ],
    secret_key_base: secret_key_base,
    # LiveView websockets: the public host (Phase 6, behind TLS) plus loopback,
    # because the console is reached through an SSH tunnel until then. Port 4000
    # is published on 127.0.0.1 only, so a loopback origin means a local client.
    check_origin: ["//#{host}", "//localhost", "//127.0.0.1"]

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :envex, EnvexWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :envex, EnvexWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end
