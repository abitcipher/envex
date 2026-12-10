defmodule Envex.Providers.Remote do
  @moduledoc """
  Containers on remote servers, as their agents report them (through
  xds_server, `Envex.Bridge`). Each becomes a workload with `server` set:
  its routes are served by that server only, and its services are that
  server's own. Reports from servers without a certificate (revoked) are
  ignored. A report replaces everything earlier from that server.
  """

  use GenServer

  alias Envex.Providers.Docker.Mapper
  alias Envex.{Store, Workload}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Re-applies the reports (after a server was added or revoked)."
  def refresh, do: if(Process.whereis(__MODULE__), do: send(__MODULE__, :refresh), else: :ok)

  @doc "Wasm modules each (allowed) remote server has: `%{server => [file]}`."
  def wasm_modules do
    GenServer.call(__MODULE__, :wasm_modules)
  catch
    :exit, _ -> %{}
  end

  @doc "Reports kept: `%{server => %{containers: n, at: DateTime}}`."
  def summary, do: GenServer.call(__MODULE__, :summary)

  @impl true
  def init(_opts) do
    Envex.Bridge.subscribe()
    # The tunnel sidecar's config, for the servers already added.
    Envex.Tunnel.sync()
    {:ok, %{reports: %{}}, {:continue, :fetch}}
  end

  @impl true
  def handle_continue(:fetch, state), do: {:noreply, fetch(state)}

  @impl true
  def handle_info(:xds_hello, state), do: {:noreply, fetch(state)}
  def handle_info(:refresh, state), do: {:noreply, apply_reports(state)}

  def handle_info({:agent_report, r}, state),
    do: {:noreply, apply_reports(%{state | reports: Map.put(state.reports, r.server, r)})}

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def handle_call(:wasm_modules, _from, state) do
    allowed = MapSet.new(Envex.Remote.servers(), & &1.name)

    {:reply,
     for({s, r} <- state.reports, MapSet.member?(allowed, s), into: %{}, do: {s, r.wasm_modules}),
     state}
  end

  def handle_call(:summary, _from, state) do
    {:reply,
     Map.new(state.reports, fn {s, r} ->
       {s,
        %{
          containers: length(r.containers),
          at: DateTime.from_unix!(r.received_unix_ms, :millisecond)
        }}
     end), state}
  end

  # xds_server keeps the last report per server; ask it after a (re)connect.
  defp fetch(state) do
    case Envex.Bridge.agent_reports() do
      {:ok, reports} -> apply_reports(%{state | reports: Map.new(reports, &{&1.server, &1})})
      _ -> state
    end
  catch
    :exit, _ -> state
  end

  defp apply_reports(state) do
    allowed = MapSet.new(Envex.Remote.servers(), & &1.name)

    workloads =
      for {server, r} <- state.reports,
          MapSet.member?(allowed, server),
          json <- r.containers,
          w = workload(server, json),
          w != nil,
          do: w

    Store.replace_all(:remote, workloads)
    state
  end

  @doc false
  def workload(server, json) do
    with {:ok, %{"Id" => _} = c} <- Jason.decode(json),
         true <- Mapper.running?(c) do
      c = Map.update(c, "Created", nil, &created/1)
      w = Mapper.from_inspect(c)

      %Workload{
        w
        | provider: :remote,
          server: server,
          id: "#{server}/#{w.id}",
          name: "#{server}/#{w.name}",
          # Services are named after the container, prefixed by the compiler
          # (`<server>--`), not after the display name.
          group_hint: w.group_hint || w.name
      }
    else
      _ -> nil
    end
  end

  defp created(unix) when is_integer(unix),
    do: unix |> DateTime.from_unix!() |> DateTime.to_iso8601()

  defp created(other), do: other
end
