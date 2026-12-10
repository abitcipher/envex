defmodule Envex.Settings do
  @moduledoc """
  The one schema for every console setting. The Settings page is generated
  from it, and screens only read the effective values.

  Two scopes:

  * `:browser`: the operator's preferences, kept in this browser
    (localStorage `envex:prefs`). Each LiveView receives them as connect
    params, so a change applies on the next page without a reload.
    Theme is the exception: Phoenix's inline FOUC script keeps it in
    `phx:theme`, so it applies before first paint.
  * `:server`: deployment configuration from environment variables. Shown
    read-only with its source. Editing it needs persisted config (later phase).

  To add an option: add a `%Setting{}` here. Nothing else is needed for it to
  appear on /settings; read it with `get/2`.
  """

  use Gettext, backend: EnvexWeb.Gettext

  alias Envex.Settings.Setting

  @groups [
    {"appearance", gettext_noop("Appearance")},
    {"topology", gettext_noop("Topology")},
    {"discovery", gettext_noop("Docker discovery")},
    {"kubernetes", gettext_noop("Kubernetes")},
    {"dataplane", gettext_noop("Data plane")},
    {"tls", gettext_noop("HTTPS & certificates")},
    {"access", gettext_noop("Console access")},
    # Not schema settings: managed objects, rendered by SettingsLive itself.
    {"account", gettext_noop("Your account")},
    {"users", gettext_noop("Users")},
    {"tokens", gettext_noop("API tokens")}
  ]

  @doc "`{key, label}` in display order; labels in the current language."
  def groups,
    do: for({key, label} <- @groups, do: {key, Gettext.gettext(EnvexWeb.Gettext, label)})

  @doc "Every setting, in display order."
  def all do
    [
      %Setting{
        key: "language",
        scope: :browser,
        group: "appearance",
        label: gettext("Language"),
        description:
          gettext(
            "Browser language follows your browser's preferred languages and falls back to English. Saved in this browser (a cookie), so even the first page is in your language."
          ),
        options: [{"auto", gettext("Browser language")} | language_options()],
        default: "auto",
        control: :select
      },
      %Setting{
        key: "theme",
        scope: :browser,
        group: "appearance",
        label: gettext("Color theme"),
        description: gettext("System follows your operating system's light or dark setting."),
        options: [
          {"system", gettext("System")},
          {"light", gettext("Light")},
          {"dark", gettext("Dark")}
        ],
        default: "system"
      },
      %Setting{
        key: "topology_view",
        scope: :browser,
        group: "topology",
        label: gettext("Topology view"),
        description:
          gettext(
            "Interactive adds pan, zoom and path tracing (loads ~190 KB once). Classic is a plain drawing with no extra download. If Interactive fails to load, Classic is shown automatically."
          ),
        options: [{"interactive", gettext("Interactive")}, {"classic", gettext("Classic")}],
        default: :server
      },
      server(
        "ui_topology",
        "topology",
        gettext("Default topology view"),
        "ENVEX_UI_TOPOLOGY",
        "interactive",
        gettext("Used by browsers that haven't chosen a view.")
      ),
      server(
        "docker",
        "discovery",
        gettext("Docker provider"),
        "ENVEX_DOCKER",
        "true",
        gettext("false: no Docker discovery at all (envex in a Kubernetes cluster).")
      ),
      server(
        "kubernetes",
        "kubernetes",
        gettext("Kubernetes provider"),
        "ENVEX_KUBERNETES",
        "false",
        gettext(
          "true: route Ingresses of envex's class to their pods. Read-only, except the two options below that say otherwise."
        )
      ),
      server(
        "kubeconfig",
        "kubernetes",
        gettext("Kubeconfig"),
        "ENVEX_KUBECONFIG",
        gettext("(in the cluster: the pod's service account)"),
        gettext(
          "Path of a kubeconfig when envex runs outside the cluster (token or client certificate)."
        )
      ),
      server(
        "ingress_class",
        "kubernetes",
        gettext("Ingress class"),
        "ENVEX_INGRESS_CLASS",
        "envex",
        gettext(
          "Ingresses with this ingressClassName are routed; edge.* annotations are their options."
        )
      ),
      server(
        "ingress_default",
        "kubernetes",
        gettext("Default class"),
        "ENVEX_INGRESS_DEFAULT",
        "false",
        gettext("true: also route Ingresses that name no class.")
      ),
      server(
        "ingress_secrets",
        "kubernetes",
        gettext("Certificates from TLS Secrets"),
        "ENVEX_INGRESS_SECRETS",
        "false",
        gettext(
          "true: serve the certificates in the Secrets Ingresses name (reads Secrets); otherwise their tls hosts get ACME certificates."
        )
      ),
      server(
        "ingress_address",
        "kubernetes",
        gettext("Ingress status address"),
        "ENVEX_INGRESS_ADDRESS",
        gettext("(not written)"),
        gettext("Written into each Ingress's status, so kubectl get ingress shows it.")
      ),
      server(
        "label_prefix",
        "discovery",
        gettext("Label prefix"),
        "ENVEX_LABEL_PREFIX",
        "edge.",
        gettext("Docker labels starting with this prefix are read.")
      ),
      server(
        "edge_network",
        "discovery",
        gettext("Edge network"),
        "ENVEX_EDGE_NETWORK",
        "envex_edge",
        gettext("Docker network shared by Envoy and routed containers.")
      ),
      server(
        "debounce_ms",
        "discovery",
        gettext("Change debounce (ms)"),
        "ENVEX_DEBOUNCE_MS",
        "150",
        gettext("Additions are batched for this long; drains and removals are pushed at once.")
      ),
      server(
        "resync_ms",
        "discovery",
        gettext("Full resync interval (ms)"),
        "ENVEX_RESYNC_MS",
        "30000",
        gettext("Safety net: re-list all containers periodically in case an event was missed.")
      ),
      server(
        "docker_host",
        "discovery",
        gettext("Docker API"),
        "DOCKER_HOST",
        "unix:///var/run/docker.sock",
        gettext("Read-only access (through the socket proxy in compose).")
      ),
      server(
        "xds_control",
        "dataplane",
        gettext("xds_server control API"),
        "ENVEX_XDS_CONTROL",
        "127.0.0.1:18001",
        gettext("Where routing snapshots are applied.")
      ),
      server(
        "envoy_admin",
        "dataplane",
        gettext("Envoy admin APIs"),
        "ENVOY_ADMIN_URLS",
        "envoy-edge-1=http://127.0.0.1:9901",
        gettext("Read-only endpoints polled for health and config, as node-id=url pairs.")
      ),
      server(
        "web_port",
        "dataplane",
        gettext("Envoy HTTP listener port"),
        "ENVEX_WEB_PORT",
        "8080",
        gettext("Port inside the Envoy container.")
      ),
      server(
        "probe_url",
        "dataplane",
        gettext("Route tester target"),
        "ENVEX_PROBE_URL",
        "http://127.0.0.1:80",
        gettext("Envoy listener the route tester sends requests to.")
      ),
      server(
        "websecure_port",
        "tls",
        gettext("Envoy HTTPS listener port"),
        "ENVEX_WEBSECURE_PORT",
        "8443",
        gettext("Port inside the Envoy container; opened once the first certificate exists.")
      ),
      server(
        "acme_directory",
        "tls",
        gettext("ACME directory"),
        "ENVEX_ACME_DIRECTORY",
        "(off)",
        gettext(
          "Certificate authority for edge.tls=true routes, e.g. Let's Encrypt. Off: only certificates already on disk are served."
        )
      ),
      server(
        "acme_email",
        "tls",
        gettext("ACME contact email"),
        "ENVEX_ACME_EMAIL",
        "(none)",
        gettext("Optional. The CA may send expiry warnings here.")
      ),
      server(
        "certs_dir",
        "tls",
        gettext("Certificate directory"),
        "ENVEX_CERTS_DIR",
        "/var/lib/envex/certs",
        gettext("Shared read-only with Envoy. Keys are readable by Envoy's group only.")
      ),
      server(
        "admin_user",
        "access",
        gettext("Admin user name"),
        "ENVEX_ADMIN_USER",
        "admin",
        gettext("The one console account.")
      ),
      %Setting{
        key: "admin_password",
        scope: :server,
        group: "access",
        label: gettext("Admin password"),
        env: "ENVEX_ADMIN_PASSWORD_HASH",
        default:
          gettext("not set: console reachable only directly (SSH tunnel), never through Envoy"),
        secret: true,
        description:
          gettext(
            "Stored as a PBKDF2 hash only. Set or change it with `just admin-password`; changing it signs every session out."
          )
      },
      server(
        "console_public",
        "access",
        gettext("Public console"),
        "ENVEX_CONSOLE_PUBLIC",
        "false",
        gettext("true: the console is routed at console.<domain> over HTTPS (needs a password).")
      )
    ]
  end

  defp language_options do
    for l <- Envex.Locales.all() do
      {l.code, if(l.beta, do: "#{l.name} (#{gettext("beta")})", else: l.name)}
    end
  end

  defp server(key, group, label, env, default, description) do
    %Setting{
      key: key,
      scope: :server,
      group: group,
      label: label,
      env: env,
      default: default,
      description: description
    }
  end

  def browser_settings, do: Enum.filter(all(), &(&1.scope == :browser))

  @doc "Default browser preferences. `topology_view` follows the server default."
  def defaults do
    Map.new(browser_settings(), fn
      %Setting{default: :server, key: "topology_view"} ->
        {"topology_view", Application.get_env(:envex, :topology_mode, "interactive")}

      s ->
        {s.key, s.default}
    end)
  end

  @doc """
  Effective browser preferences from untrusted input (connect params or an
  event). Unknown keys and invalid values are dropped and replaced by defaults.
  """
  def cast(input) when is_map(input) do
    valid =
      for %Setting{key: key, options: options} <- browser_settings(),
          value = Map.get(input, key),
          is_binary(value),
          value in Enum.map(options, &elem(&1, 0)),
          into: %{},
          do: {key, value}

    Map.merge(defaults(), valid)
  end

  def cast(_), do: defaults()

  @doc "Validate one change. Returns `{:ok, prefs}` or `:error`."
  def put(prefs, key, value) do
    case Enum.find(browser_settings(), &(&1.key == key)) do
      %Setting{options: options} when is_binary(value) ->
        if value in Enum.map(options, &elem(&1, 0)),
          do: {:ok, Map.put(prefs, key, value)},
          else: :error

      _ ->
        :error
    end
  end

  def get(prefs, key), do: Map.get(prefs, key) || Map.fetch!(defaults(), key)

  @doc "Server settings with their effective value and where it came from."
  def server_values(env \\ &System.get_env/1) do
    for %Setting{scope: :server} = s <- all() do
      case env.(s.env) do
        v when v in [nil, ""] -> %{setting: s, value: s.default, source: :default}
        # Secrets are never displayed, only whether they are set.
        _ when s.secret -> %{setting: s, value: gettext("set (hidden)"), source: :env}
        v -> %{setting: s, value: v, source: :env}
      end
    end
  end
end
