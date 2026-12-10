defmodule Envex.Workload do
  @moduledoc """
  A provider-neutral view of one running unit (for Docker: a container).

  Providers turn their native objects into workloads; `Envex.Compiler` only
  ever sees workloads.
  """

  @type health :: :none | :starting | :healthy | :unhealthy
  @type state :: :running | :draining

  @type t :: %__MODULE__{
          provider: atom(),
          id: String.t(),
          name: String.t(),
          labels: %{String.t() => String.t()},
          networks: %{String.t() => String.t()},
          exposed_ports: [pos_integer()],
          created_at: DateTime.t(),
          state: state(),
          health: health(),
          group_hint: String.t() | nil,
          source: String.t() | nil,
          image: String.t() | nil,
          target: String.t() | nil,
          server: String.t() | nil
        }

  @enforce_keys [:provider, :id, :name]
  defstruct provider: nil,
            id: nil,
            name: nil,
            labels: %{},
            networks: %{},
            exposed_ports: [],
            created_at: ~U[1970-01-01 00:00:00Z],
            state: :running,
            health: :none,
            # Default service name for replicas, e.g. compose "project-service"
            group_hint: nil,
            # Where it was declared, if not Docker (e.g. a route file's name)
            source: nil,
            # Container image (Docker), shown in the Connector's palette
            image: nil,
            # Routes to a container by name instead of its own address
            # (Connector); Envex.Targets resolves it before compiling.
            target: nil,
            # The remote server it runs on (Envex.Providers.Remote); nil = here
            server: nil

  @doc "Short id for logs and the UI."
  def short_id(%__MODULE__{id: id}), do: String.slice(id, 0, 12)
end
