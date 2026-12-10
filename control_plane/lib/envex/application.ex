defmodule Envex.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    Envex.OIDC.check_config()

    children =
      [
        EnvexWeb.Telemetry,
        {DNSCluster, query: Application.get_env(:envex, :dns_cluster_query) || :ignore},
        {Phoenix.PubSub, name: Envex.PubSub},
        {Task.Supervisor, name: Envex.TaskSupervisor},
        Envex.Auth.Throttle,
        Envex.Tokens,
        Envex.Users,
        # Subscribes before the Planner starts, so the first plan is recorded.
        Envex.History,
        Envex.Telemetry,
        Envex.EnvoyAdmin,
        # Before the Planner: it subscribes to plans and owns the table the
        # Planner reads certificates from.
        Envex.Certs,
        Envex.Domains
      ] ++ bridge() ++ quarantine() ++ [core(), EnvexWeb.Endpoint]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Envex.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Store, Planner and providers restart together, in order: if the Store
  # (and its ETS table) dies, providers must re-list into the new one.
  defp core do
    providers =
      if config(:start_providers, true) do
        file =
          if Application.get_env(:envex, Envex.Providers.File, [])[:dir],
            do: [Envex.Providers.File],
            else: []

        docker =
          if :docker in config(:providers, [:docker]), do: [Envex.Providers.Docker], else: []

        kubernetes =
          if Envex.Providers.Kubernetes.enabled?(), do: [Envex.Providers.Kubernetes], else: []

        docker ++ [Envex.Connector | file] ++ kubernetes
      else
        []
      end

    %{
      id: Envex.Core,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [[Envex.Store, Envex.Planner | providers], [strategy: :rest_for_one, name: Envex.Core]]}
    }
  end

  defp bridge, do: if(config(:start_bridge, true), do: [Envex.Bridge], else: [])

  # Listens to Envoy's refusals (through the bridge's events).
  defp quarantine,
    do:
      if(config(:start_bridge, true),
        do: [Envex.WasmQuarantine, Envex.Providers.Remote],
        else: []
      )

  defp config(key, default), do: Keyword.get(Application.get_env(:envex, :core, []), key, default)

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    EnvexWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
