defmodule Envex.IRFixtures do
  @moduledoc false
  alias Envex.Control.V1alpha1, as: IR

  def route(name, hosts, path, service, opts \\ []) do
    %IR.Route{
      name: name,
      hosts: hosts,
      path: path(path),
      service: service,
      strip_prefix: Keyword.get(opts, :strip_prefix, false),
      priority: Keyword.get(opts, :priority, 0)
    }
  end

  def path({:exact, p}), do: %IR.PathMatch{kind: {:exact, p}}
  def path({:regex, p}), do: %IR.PathMatch{kind: {:regex, p}}
  def path(p) when is_binary(p), do: %IR.PathMatch{kind: {:prefix, p}}

  def service(name, ips, opts \\ []) do
    %IR.Service{
      name: name,
      endpoints:
        for ip <- ips do
          %IR.Endpoint{
            address: ip,
            port: 80,
            health: Keyword.get(opts, :health, :ENDPOINT_HEALTH_HEALTHY),
            origin: %IR.Origin{attributes: %{"name" => "c-" <> ip}}
          }
        end
    }
  end

  def snapshot(routes, services, generation \\ 1),
    do: %IR.Snapshot{generation: generation, routes: routes, services: services}

  def demo do
    snapshot(
      [
        route("web", ["app.test", "*.app.test"], "/", "web"),
        route("api", ["app.test"], "/api", "api", strip_prefix: true),
        route("health", ["app.test"], {:exact, "/healthz"}, "api")
      ],
      [service("web", ["10.0.0.2", "10.0.0.3"]), service("api", ["10.0.0.4"])]
    )
  end
end
