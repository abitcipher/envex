defmodule Envex.DockerActions do
  @moduledoc """
  Changes envex makes on its host's Docker (envex owns its host): attach a
  container to the edge network so Envoy can reach it; start, stop, restart.

  Calls go through the write socket proxy (`ENVEX_DOCKER_WRITE_HOST`), which
  only the control plane can reach. Without it, actions are unavailable and
  the UI says so. The Docker provider sees the result through Docker's own
  events, like any other change.
  """

  require Logger

  alias Envex.Providers.Docker.Client
  alias Envex.Store

  defp config, do: Application.get_env(:envex, __MODULE__, [])

  @doc "Can envex change Docker here?"
  def available?, do: config()[:host] not in [nil, ""]

  defp req, do: Client.new(config()[:host])

  defp edge_network,
    do: Application.get_env(:envex, :core, [])[:edge_network] || "envex_edge"

  @doc "Connects a running container to the edge network."
  @spec connect_to_edge(String.t()) :: :ok | {:error, String.t()}
  def connect_to_edge(container_id) do
    with :ok <- check() do
      # The Store may not have seen a container that just started; Docker
      # itself checks that it exists.
      case Store.get(:docker, container_id) do
        nil -> connect(container_id, String.slice(container_id, 0, 12))
        w -> if Map.has_key?(w.networks, edge_network()), do: :ok, else: connect(w.id, w.name)
      end
    end
  end

  defp connect(id, name) do
    req()
    |> Client.connect_network(edge_network(), id)
    |> done("connect #{name} to #{edge_network()}")
  end

  @doc """
  Starts, stops or restarts a container (recorded on the timeline). `name`
  is only for the record.
  """
  @spec container(String.t(), :start | :stop | :restart, String.t() | nil) ::
          :ok | {:error, String.t()}
  def container(container_id, action, name \\ nil) when action in [:start, :stop, :restart] do
    name = name || String.slice(container_id, 0, 12)

    with :ok <- check() do
      result = req() |> Client.container_action(container_id, action) |> done("#{action} #{name}")

      case result do
        :ok -> Envex.History.note(:docker, :info, "#{verb(action)} #{name}", "from the console")
        {:error, msg} -> Envex.History.note(:docker, :error, "Could not #{action} #{name}", msg)
      end

      result
    end
  end

  defp verb(:start), do: "Started"
  defp verb(:stop), do: "Stopped"
  defp verb(:restart), do: "Restarted"

  @doc "The last `tail` log lines of a container: `[{:stdout | :stderr, line}]`."
  def logs(container_id, tail \\ 200) do
    case Client.logs(read_req(), container_id, tail) do
      {:ok, lines} -> {:ok, lines}
      {:error, reason} -> {:error, "logs: #{describe(reason)}"}
    end
  end

  @doc """
  Containers that match a Connector target (a name, or a compose service)
  but aren't running: what a Start button can bring back.
  """
  def stopped(ref) do
    case Client.list_all(read_req()) do
      {:ok, list} ->
        for c <- list, c["State"] != "running", summary = summary(c), ref in summary.refs do
          Map.delete(summary, :refs)
        end

      {:error, _} ->
        []
    end
  end

  # A listed container, and the names a Connector target may use for it: its
  # own name and, for compose containers, "project-service". (Computed here,
  # not inside a `for`: a nil binding there would filter the container out.)
  defp summary(c) do
    name = c["Names"] |> List.wrap() |> List.first("") |> String.trim_leading("/")
    labels = c["Labels"] || %{}

    service =
      case labels do
        %{"com.docker.compose.project" => p, "com.docker.compose.service" => s} -> ["#{p}-#{s}"]
        _ -> []
      end

    %{id: c["Id"], name: name, state: c["State"], status: c["Status"], refs: [name | service]}
  end

  # Reads go through the read-only proxy, like the Docker provider's.
  defp read_req,
    do:
      Client.new(
        Application.get_env(:envex, Envex.Providers.Docker, [])[:host] ||
          "unix:///var/run/docker.sock"
      )

  defp check,
    do:
      if(available?(),
        do: :ok,
        else: {:error, "Docker changes are not enabled (ENVEX_DOCKER_WRITE_HOST)"}
      )

  defp done(:ok, what) do
    Logger.info("docker: #{what}")
    :ok
  end

  defp done({:error, reason}, what) do
    Logger.warning("docker: #{what} failed: #{inspect(reason)}")
    {:error, "#{what} failed: #{describe(reason)}"}
  end

  defp describe({:http, status, msg}), do: "#{msg} (HTTP #{status})"
  defp describe(%{__exception__: true} = e), do: Exception.message(e)
  defp describe(other), do: inspect(other)
end
