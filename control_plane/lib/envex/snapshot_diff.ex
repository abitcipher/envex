defmodule Envex.SnapshotDiff do
  @moduledoc """
  Pure: human-readable changes between two IR snapshots, e.g.
  `+ endpoint 10.0.0.5:80 → web` or `~ route web: hosts`.
  """

  alias Envex.Control.V1alpha1, as: IR

  @type change :: %{
          op: :added | :removed | :changed,
          kind: :route | :service | :endpoint,
          name: String.t(),
          detail: String.t() | nil
        }

  @spec diff(IR.Snapshot.t() | nil, IR.Snapshot.t()) :: [change()]
  def diff(nil, %IR.Snapshot{} = new), do: diff(%IR.Snapshot{}, new)

  def diff(%IR.Snapshot{} = old, %IR.Snapshot{} = new) do
    routes(old, new) ++ services(old, new) ++ endpoints(old, new)
  end

  @doc """
  Addresses that work in `old` and wouldn't in `new`, for the Apply dialog:
  an HTTP host and path (`console.example.com/`) that no route serves any
  more, or only with no endpoints left; a TCP port (with its TLS
  passthrough names) or a UDP port likewise. Only what serves now counts:
  a route that is already down isn't lost again. Sorted.
  """
  @spec lost(IR.Snapshot.t() | nil, IR.Snapshot.t()) :: [String.t()]
  def lost(nil, _new), do: []

  def lost(%IR.Snapshot{} = old, %IR.Snapshot{} = new) do
    old |> serving() |> MapSet.difference(serving(new)) |> Enum.sort()
  end

  defp serving(%IR.Snapshot{} = snap) do
    up = for svc <- snap.services, svc.endpoints != [], into: MapSet.new(), do: svc.name

    http =
      for r <- snap.routes,
          r.redirect != nil or MapSet.member?(up, r.service),
          h <- r.hosts,
          do: h <> path_text(r.path)

    tcp =
      for r <- snap.tcp_routes,
          MapSet.member?(up, r.service),
          sni <- if(r.sni_hosts == [], do: [nil], else: r.sni_hosts),
          do: "TCP #{r.port}" <> if(sni, do: " (#{sni})", else: "")

    udp = for r <- snap.udp_routes, MapSet.member?(up, r.service), do: "UDP #{r.port}"
    MapSet.new(http ++ tcp ++ udp)
  end

  defp path_text(%IR.PathMatch{kind: {:prefix, p}}), do: p
  defp path_text(%IR.PathMatch{kind: {:exact, p}}), do: " = " <> p
  defp path_text(%IR.PathMatch{kind: {:regex, p}}), do: " ~ " <> p
  defp path_text(_), do: "/"

  @doc "One-line summary, e.g. `+2 endpoints, −1 route`."
  @spec summary([change()]) :: String.t()
  def summary([]), do: "no routing change"

  def summary(changes) do
    changes
    |> Enum.frequencies_by(&{&1.op, &1.kind})
    |> Enum.sort()
    |> Enum.map_join(", ", fn {{op, kind}, n} ->
      "#{sign(op)}#{n} #{kind}#{if n == 1, do: "", else: "s"}"
    end)
  end

  defp sign(:added), do: "+"
  defp sign(:removed), do: "−"
  defp sign(:changed), do: "~"

  @route_fields [
    :hosts,
    :path,
    :service,
    :priority,
    :strip_prefix,
    :timeout_ms,
    :https_redirect,
    :certificate,
    :policy,
    :host_rewrite,
    :path_rewrite
  ]
  @service_fields [:protocol, :lb_policy, :connect_timeout_ms, :health_check, :upstream_tls]

  defp routes(old, new), do: compare(old.routes, new.routes, :route, @route_fields)
  defp services(old, new), do: compare(old.services, new.services, :service, @service_fields)

  defp compare(old, new, kind, fields) do
    old = Map.new(old, &{&1.name, &1})
    new = Map.new(new, &{&1.name, &1})

    added =
      for {n, _} <- new,
          not Map.has_key?(old, n),
          do: %{op: :added, kind: kind, name: n, detail: nil}

    removed =
      for {n, _} <- old,
          not Map.has_key?(new, n),
          do: %{op: :removed, kind: kind, name: n, detail: nil}

    changed =
      for {n, a} <- old,
          b = new[n],
          b != nil,
          diff = Enum.filter(fields, &(Map.get(a, &1) != Map.get(b, &1))),
          diff != [] do
        %{op: :changed, kind: kind, name: n, detail: Enum.map_join(diff, ", ", &Atom.to_string/1)}
      end

    Enum.sort_by(added ++ removed ++ changed, & &1.name)
  end

  defp endpoints(old, new) do
    old = endpoint_map(old)
    new = endpoint_map(new)

    added = for {k, _} <- new, not Map.has_key?(old, k), do: endpoint_change(:added, k, nil)
    removed = for {k, _} <- old, not Map.has_key?(new, k), do: endpoint_change(:removed, k, nil)

    changed =
      for {k, a} <- old, b = new[k], b != nil, a.health != b.health or a.weight != b.weight do
        endpoint_change(:changed, k, "#{health(a.health)} → #{health(b.health)}")
      end

    Enum.sort_by(added ++ removed ++ changed, & &1.name)
  end

  defp endpoint_map(%IR.Snapshot{services: services}) do
    for s <- services, e <- s.endpoints, into: %{}, do: {{s.name, "#{e.address}:#{e.port}"}, e}
  end

  defp endpoint_change(op, {service, addr}, detail),
    do: %{op: op, kind: :endpoint, name: "#{addr} → #{service}", detail: detail}

  defp health(:ENDPOINT_HEALTH_DRAINING), do: "draining"
  defp health(:ENDPOINT_HEALTH_UNHEALTHY), do: "unhealthy"
  defp health(_), do: "healthy"
end
