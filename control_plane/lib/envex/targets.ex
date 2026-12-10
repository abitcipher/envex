defmodule Envex.Targets do
  @moduledoc """
  Workloads that route to a container by name (the Connector, `target`)
  become one workload per matching running container, with that
  container's live networks, ports, health and state. Pure; the Planner
  runs it before every compile, so a container that starts, scales or
  moves is followed like any labelled one.

  A target matches a container's name, or its compose service
  (`project-service`, all replicas).
  """

  alias Envex.{Diagnostic, Workload}

  @spec expand([Workload.t()]) :: {[Workload.t()], [Diagnostic.t()]}
  def expand(workloads) do
    {targeted, plain} = Enum.split_with(workloads, &(&1.target != nil))
    containers = Enum.filter(plain, &(&1.provider == :docker))

    {expanded, diags} =
      Enum.reduce(targeted, {[], []}, fn tw, {ws, ds} ->
        case Enum.filter(containers, &matches?(&1, tw.target)) do
          [] ->
            d =
              Diagnostic.warning(
                :target_missing,
                "no running container #{inspect(tw.target)}",
                workload: tw.name,
                route: tw.group_hint
              )

            {ws, [d | ds]}

          matches ->
            {ws ++ Enum.map(matches, &copy(tw, &1)), ds}
        end
      end)

    {plain ++ expanded, Enum.reverse(diags)}
  end

  defp matches?(%Workload{name: n, group_hint: g}, target), do: target == n or target == g

  defp copy(%Workload{} = tw, %Workload{} = c) do
    %Workload{
      tw
      | id: "#{tw.id}@#{Workload.short_id(c)}",
        name: "#{tw.group_hint}@#{c.name}",
        networks: c.networks,
        exposed_ports: c.exposed_ports,
        health: c.health,
        state: c.state,
        image: c.image,
        target: nil
    }
  end
end
