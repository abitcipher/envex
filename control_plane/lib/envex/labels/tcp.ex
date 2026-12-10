defmodule Envex.Labels.Tcp do
  @moduledoc """
  TCP routes from labels: `edge.tcp.<name>.<key>`.

      edge.tcp.mysql.port: "3307"          # Envoy listens here (required)
      edge.tcp.mysql.target_port: "3306"   # the container's port (default: its one exposed port)
      edge.tcp.mysql.ipallow: "10.0.0.0/8" # who may connect (required on a published port)
      edge.tcp.mysql.network: "..."        # which of the container's networks
      edge.tcp.mysql.backend.tls: "true"   # + .servername / .insecure, as for HTTP
      edge.tcp.mysql.servers: "main"       # which servers listen (default: all)
      edge.tcp.mysql.weight: "2"           # this replica's share (1-128, default 1)
      edge.tcp.mail.sni: "mail.example.com" # TLS passthrough for these names

  With `sni` (host names, comma-separated, `*.example.com` allowed) only
  TLS connections asking for those names are forwarded, still encrypted:
  the app holds the certificate. Without `port` such a route sits on the
  HTTPS entrypoint (443) next to envex's own HTTPS sites; with one, routes
  on that port share it by name.

  Route files and the Connector produce the same labels. Pure.

  UDP routes use the same parser (`parse/3` with `:udp`):
  `edge.udp.<name>.port`, `target_port`, `ipallow`, `network`, `servers`,
  `weight` and `idle_timeout` (a session without datagrams ends; default
  60s). UDP has no TLS, so no `backend.tls*` or `sni`.
  """

  alias Envex.Diagnostic

  defmodule Spec do
    @moduledoc "One TCP route asked for by a workload."
    @type t :: %__MODULE__{}
    defstruct [
      :name,
      :port,
      :target_port,
      :network,
      ip_allow: [],
      weight: 1,
      backend_tls: false,
      backend_tls_servername: nil,
      backend_tls_insecure: false,
      servers: [],
      sni: [],
      idle_timeout_ms: nil
    ]
  end

  @keys ~w(port target_port ipallow network backend.tls backend.tls.servername backend.tls.insecure servers
            weight sni)
  @name ~r/^[a-z0-9][a-z0-9-]{0,40}$/

  @udp_keys ~w(port target_port ipallow network servers weight idle_timeout)

  def keys, do: @keys
  def keys(:tcp), do: @keys
  def keys(:udp), do: @udp_keys

  @doc "Does this workload ask for any TCP (or UDP) route?"
  def any?(labels, prefix, kind \\ :tcp),
    do: Enum.any?(labels, fn {k, _} -> String.starts_with?(k, "#{prefix}#{kind}.") end)

  @doc "The workload's TCP (or UDP) routes, and problems with them."
  @spec parse(%{String.t() => String.t()}, String.t(), :tcp | :udp) ::
          {[Spec.t()], [Diagnostic.t()]}
  def parse(labels, prefix \\ "edge.", kind \\ :tcp) do
    keys = keys(kind)

    {grouped, unknown} =
      Enum.reduce(labels, {%{}, []}, fn {key, value}, {acc, bad} ->
        case String.split(key, "#{prefix}#{kind}.", parts: 2) do
          ["", rest] ->
            case String.split(rest, ".", parts: 2) do
              [name, k] ->
                if k in keys,
                  do: {Map.update(acc, name, %{k => value}, &Map.put(&1, k, value)), bad},
                  else: {acc, [key | bad]}

              _ ->
                {acc, [key | bad]}
            end

          _ ->
            {acc, bad}
        end
      end)

    unknown_diags =
      for key <- Enum.sort(unknown),
          do: Diagnostic.warning(:unknown_label, "unknown label #{inspect(key)} ignored (typo?)")

    {specs, diags} =
      grouped
      |> Enum.sort()
      |> Enum.map(fn {name, kv} -> build(name, kv, kind) end)
      |> Enum.reduce({[], []}, fn
        {:ok, s}, {ok, ds} -> {[s | ok], ds}
        {:error, d}, {ok, ds} -> {ok, ds ++ d}
      end)

    {Enum.reverse(specs), unknown_diags ++ diags}
  end

  defp build(name, kv, :udp) do
    ctx = [route: "udp." <> name]

    results = [
      check(Regex.match?(@name, name), "udp route names are lowercase letters, digits and -"),
      req_port(kv["port"], "port"),
      opt_port(kv["target_port"], "target_port"),
      ipallow(kv["ipallow"]),
      if(kv["servers"], do: Envex.Labels.server_names(kv["servers"]), else: {:ok, []}),
      weight(kv["weight"]),
      idle_timeout(kv["idle_timeout"])
    ]

    case for({:error, msg} <- results, do: msg) do
      [] ->
        [_, {:ok, port}, {:ok, target}, {:ok, cidrs}, {:ok, servers}, {:ok, weight}, {:ok, idle}] =
          results

        {:ok,
         %Spec{
           name: name,
           port: port,
           target_port: target,
           network: kv["network"] && String.trim(kv["network"]),
           ip_allow: cidrs,
           servers: servers,
           weight: weight,
           idle_timeout_ms: idle
         }}

      msgs ->
        {:error, for(m <- msgs, do: Diagnostic.error(:invalid_label, "udp.#{name}: #{m}", ctx))}
    end
  end

  defp build(name, kv, :tcp) do
    ctx = [route: "tcp." <> name]

    results = [
      check(Regex.match?(@name, name), "tcp route names are lowercase letters, digits and -"),
      if(kv["sni"], do: opt_port(kv["port"], "port"), else: req_port(kv["port"], "port")),
      opt_port(kv["target_port"], "target_port"),
      ipallow(kv["ipallow"]),
      opt_bool(kv["backend.tls"], "backend.tls"),
      opt_bool(kv["backend.tls.insecure"], "backend.tls.insecure"),
      if(kv["servers"], do: Envex.Labels.server_names(kv["servers"]), else: {:ok, []}),
      weight(kv["weight"]),
      sni(kv["sni"])
    ]

    case for({:error, msg} <- results, do: msg) do
      [] ->
        [
          _,
          {:ok, port},
          {:ok, target},
          {:ok, cidrs},
          {:ok, tls},
          {:ok, insecure},
          {:ok, servers},
          {:ok, weight},
          {:ok, sni}
        ] = results

        servername =
          kv["backend.tls.servername"] &&
            String.downcase(String.trim(kv["backend.tls.servername"]))

        cond do
          tls and is_nil(servername) and not insecure ->
            {:error,
             [
               Diagnostic.error(
                 :invalid_label,
                 "backend.tls needs backend.tls.servername or backend.tls.insecure=true",
                 ctx
               )
             ]}

          true ->
            {:ok,
             %Spec{
               name: name,
               port: port,
               target_port: target,
               network: kv["network"] && String.trim(kv["network"]),
               ip_allow: cidrs,
               backend_tls: tls,
               backend_tls_servername: servername,
               backend_tls_insecure: insecure,
               servers: servers,
               weight: weight,
               sni: sni
             }}
        end

      msgs ->
        {:error, for(m <- msgs, do: Diagnostic.error(:invalid_label, "tcp.#{name}: #{m}", ctx))}
    end
  end

  defp idle_timeout(nil), do: {:ok, nil}

  defp idle_timeout(v) do
    case Envex.Labels.duration_ms(v) do
      {:ok, ms} -> {:ok, ms}
      {:error, msg} -> {:error, "idle_timeout: #{msg}"}
    end
  end

  defp check(true, _), do: :ok
  defp check(false, msg), do: {:error, msg}

  defp req_port(nil, key), do: {:error, "#{key} is required"}
  defp req_port(v, key), do: opt_port(v, key)

  defp opt_port(nil, _), do: {:ok, nil}

  defp opt_port(v, key) do
    case Integer.parse(String.trim(v)) do
      {p, ""} when p in 1..65_535 -> {:ok, p}
      _ -> {:error, "#{key} must be a port (1-65535)"}
    end
  end

  defp weight(nil), do: {:ok, 1}

  defp weight(v) do
    case Integer.parse(String.trim(v)) do
      {w, ""} when w in 1..128 -> {:ok, w}
      _ -> {:error, "weight must be an integer 1-128"}
    end
  end

  defp sni(nil), do: {:ok, []}

  defp sni(v) do
    names =
      v
      |> String.split([",", " "], trim: true)
      |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
      |> Enum.uniq()

    cond do
      names == [] ->
        {:error, "sni needs at least one host name"}

      bad = Enum.find(names, &(not host?(&1))) ->
        {:error,
         "sni: #{inspect(bad)} is not a host name (*.example.com is allowed, * alone isn't)"}

      true ->
        {:ok, Enum.sort(names)}
    end
  end

  @label ~r/\A[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\z/
  defp host?(name) do
    bare = String.replace_prefix(name, "*.", "")

    byte_size(bare) in 1..253 and
      bare |> String.split(".") |> Enum.all?(&Regex.match?(@label, &1))
  end

  defp opt_bool(nil, _), do: {:ok, false}

  defp opt_bool(v, key) do
    case String.downcase(String.trim(v)) do
      t when t in ~w(true 1 yes on) -> {:ok, true}
      f when f in ~w(false 0 no off) -> {:ok, false}
      _ -> {:error, "#{key} must be true or false"}
    end
  end

  # Same rules as the HTTP ipallow option.
  defp ipallow(nil), do: {:ok, []}

  defp ipallow(v) do
    case Envex.Policy.parse(%{"ipallow" => v}) do
      {:ok, %{ip_allow: cidrs}} -> {:ok, cidrs}
      {:error, [msg | _]} -> {:error, msg}
    end
  end
end
