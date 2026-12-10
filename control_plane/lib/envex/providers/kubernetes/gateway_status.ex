defmodule Envex.Providers.Kubernetes.GatewayStatus do
  @moduledoc """
  The status envex writes on Gateway API objects, from
  `Envex.Providers.Kubernetes.Gateway.analyze/2`. Pure: `patches/3` returns
  the merge patches to send, only for objects whose status would change.

    * **GatewayClass** (ours): `Accepted`.
    * **Gateway** (ours): `Accepted`, `Programmed`, `addresses`
      (`ENVEX_INGRESS_ADDRESS`), and per listener `Accepted`,
      `ResolvedRefs`, `Programmed`, `Conflicted`, `supportedKinds`,
      `attachedRoutes`.
    * **HTTPRoute**, **GRPCRoute** and **TCPRoute**: one `status.parents` entry per parentRef naming one of
      our Gateways (`Accepted`, `ResolvedRefs`, `PartiallyInvalid`); the
      entries of other controllers are kept, ours removed once no parentRef
      names our Gateways.

  A condition keeps its `lastTransitionTime` while its status stays the
  same, so an unchanged object isn't written again.
  """

  @group "gateway.networking.k8s.io"
  @api "/apis/gateway.networking.k8s.io/v1"

  @doc """
  `[{path, body}]`. `objects` as for the analysis (their current status
  included); options: `:controller`, `:addresses` (strings), `:now` (ISO 8601).
  """
  def patches(objects, analysis, opts) do
    controller = Keyword.fetch!(opts, :controller)
    addresses = Keyword.get(opts, :addresses, [])
    now = Keyword.get_lazy(opts, :now, &now/0)

    classes(objects, analysis, now) ++
      gateways(objects, analysis, addresses, now) ++
      xroutes(objects, :httproutes, analysis.routes, controller, now) ++
      xroutes(objects, :grpcroutes, Map.get(analysis, :grpcroutes, %{}), controller, now) ++
      xroutes(objects, :tcproutes, Map.get(analysis, :tcproutes, %{}), controller, now) ++
      xroutes(objects, :tlsroutes, Map.get(analysis, :tlsroutes, %{}), controller, now) ++
      xroutes(objects, :udproutes, Map.get(analysis, :udproutes, %{}), controller, now)
  end

  # ── GatewayClasses ─────────────────────────────────────────────────────────

  defp classes(objects, analysis, now) do
    for c <- Map.get(objects, :gatewayclasses, []),
        name = get_in(c, ["metadata", "name"]),
        name in analysis.classes,
        status = %{
          "conditions" =>
            conditions(
              [{"Accepted", true, "Accepted", "envex serves the Gateways of this class"}],
              c,
              get_in(c, ["status", "conditions"]),
              now
            )
        },
        changed?(c, status) do
      {"#{@api}/gatewayclasses/#{name}/status", body(c, status)}
    end
  end

  # ── Gateways ───────────────────────────────────────────────────────────────

  defp gateways(objects, analysis, addresses, now) do
    for gw <- Map.get(objects, :gateways, []),
        k = key(gw),
        listeners = analysis.gateways[k],
        listeners != nil,
        status = gateway_status(gw, listeners, addresses, now),
        changed?(gw, status) do
      {ns, name} = k
      {"#{@api}/namespaces/#{ns}/gateways/#{name}/status", body(gw, status)}
    end
  end

  defp gateway_status(gw, listeners, addresses, now) do
    routed = Enum.count(listeners, & &1.routed)
    all = length(listeners)

    accepted =
      cond do
        routed == all and all > 0 ->
          {"Accepted", true, "Accepted", "envex serves this Gateway"}

        routed > 0 ->
          {"Accepted", true, "ListenersNotValid",
           "#{all - routed} of #{all} listeners can't be served (see their conditions)"}

        true ->
          {"Accepted", false, "ListenersNotValid", "no listener can be served"}
      end

    programmed =
      if routed > 0,
        do: {"Programmed", true, "Programmed", "routes go to envex's Envoy"},
        else: {"Programmed", false, "Invalid", "no listener can be served"}

    old_listeners =
      Map.new(get_in(gw, ["status", "listeners"]) || [], &{&1["name"], &1["conditions"]})

    %{
      "conditions" =>
        conditions([accepted, programmed], gw, get_in(gw, ["status", "conditions"]), now),
      # None known: null removes the field (an empty list may not round-trip).
      "addresses" => if(addresses == [], do: nil, else: Enum.map(addresses, &address/1)),
      "listeners" =>
        Enum.map(listeners, fn l ->
          %{
            "name" => l.name,
            "supportedKinds" =>
              if(l.routed, do: Enum.map(l.kinds, &%{"group" => @group, "kind" => &1}), else: []),
            "attachedRoutes" => l.attached,
            "conditions" => conditions(listener_conditions(l), gw, old_listeners[l.name], now)
          }
        end)
    }
  end

  defp listener_conditions(l) do
    [
      verdict("Accepted", l.accepted, "Accepted"),
      verdict("ResolvedRefs", l.resolved, "ResolvedRefs"),
      if(l.routed,
        do: {"Programmed", true, "Programmed", ""},
        else: {"Programmed", false, "Invalid", "this listener can't be served"}
      ),
      {"Conflicted", false, "NoConflicts", ""}
    ]
  end

  defp address(a) do
    if match?({:ok, _}, :inet.parse_address(String.to_charlist(a))),
      do: %{"type" => "IPAddress", "value" => a},
      else: %{"type" => "Hostname", "value" => a}
  end

  # ── HTTPRoutes and GRPCRoutes ──────────────────────────────────────────────

  defp xroutes(objects, kind, verdicts, controller, now) do
    for hr <- Map.get(objects, kind, []),
        v = verdicts[key(hr)],
        v != nil,
        current = get_in(hr, ["status", "parents"]) || [],
        {mine, others} = Enum.split_with(current, &(&1["controllerName"] == controller)),
        mine != [] or v.parents != [],
        status = %{
          "parents" => others ++ Enum.map(v.parents, &parent(&1, v, hr, mine, controller, now))
        },
        changed?(hr, status) do
      {ns, name} = key(hr)
      {"#{api(kind)}/namespaces/#{ns}/#{kind}/#{name}/status", body(hr, status)}
    end
  end

  defp parent(p, v, hr, mine, controller, now) do
    old = Enum.find(mine, &(&1["parentRef"] == p.ref))

    wanted =
      [
        verdict("Accepted", p.accepted, "Accepted"),
        verdict("ResolvedRefs", v.resolved, "ResolvedRefs")
      ] ++
        if v.invalid == [],
          do: [],
          else: [{"PartiallyInvalid", true, "UnsupportedValue", Enum.join(v.invalid, "; ")}]

    %{
      "parentRef" => p.ref,
      "controllerName" => controller,
      "conditions" => conditions(wanted, hr, old && old["conditions"], now)
    }
  end

  # ── helpers ────────────────────────────────────────────────────────────────

  # TCPRoute and UDPRoute are only in the experimental channel, as v1alpha2.
  defp api(:tcproutes), do: "/apis/#{@group}/v1alpha2"
  defp api(:udproutes), do: "/apis/#{@group}/v1alpha2"
  defp api(_), do: @api

  defp verdict(type, :ok, reason), do: {type, true, reason, ""}
  defp verdict(type, {reason, message}, _), do: {type, false, reason, message}

  # Conditions as the API stores them; a condition whose status didn't
  # change keeps its lastTransitionTime.
  defp conditions(wanted, obj, existing, now) do
    generation = get_in(obj, ["metadata", "generation"]) || 0

    for {type, status, reason, message} <- wanted do
      s = if status, do: "True", else: "False"
      old = Enum.find(existing || [], &(&1["type"] == type))

      %{
        "type" => type,
        "status" => s,
        "reason" => reason,
        "message" => String.slice(message, 0, 1024),
        "observedGeneration" => generation,
        "lastTransitionTime" =>
          if(old && old["status"] == s, do: old["lastTransitionTime"], else: now)
      }
    end
  end

  # Whether any of the status fields we set differ.
  defp changed?(obj, status) do
    current = obj["status"] || %{}
    Enum.any?(status, fn {k, v} -> current[k] != v end)
  end

  # The resourceVersion makes a write over a newer object fail (409); the
  # newer object's watch event recomputes the status anyway.
  defp body(obj, status) do
    %{
      "metadata" => %{"resourceVersion" => get_in(obj, ["metadata", "resourceVersion"])},
      "status" => status
    }
  end

  defp key(obj), do: {get_in(obj, ["metadata", "namespace"]), get_in(obj, ["metadata", "name"])}

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
end
