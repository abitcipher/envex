defmodule Envex.Domains do
  @moduledoc """
  Is a domain ready for a route and a certificate?

    * **DNS**: its A/AAAA records include one of this server's public
      addresses. Those come from `ENVEX_PUBLIC_IPS`, or else from what the
      console's own host name (`PHX_HOST`) resolves to, so a server whose
      console is published needs no setting.
    * **Reach**: a one-off answer published through Envoy
      (`Envex.Certs.put_probe/3`) comes back when fetched by the domain's
      real DNS name, which proves the request lands on this Envoy (NAT and
      CDNs included).

  Results are cached (`results/0`) and broadcast on `"envex:domains"`.
  `precheck/1` is what the certificate issuer asks before going to the CA:
  a domain whose DNS points elsewhere would only fail validation, and
  failures count against the CA's rate limits.
  """

  use GenServer

  @table :envex_domains
  @topic "envex:domains"
  @ttl_ms 60_000
  @probe_path "/.well-known/acme-challenge/"

  @type dns :: :ok | :missing | :elsewhere | :unknown
  @type result :: %{
          host: String.t(),
          checked_at: DateTime.t(),
          dns: dns(),
          addresses: [String.t()],
          public: [String.t()],
          reach: :ok | :failed | :skipped,
          reach_detail: String.t() | nil
        }

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  def subscribe, do: Phoenix.PubSub.subscribe(Envex.PubSub, @topic)

  @doc "Latest result per host."
  @spec results() :: %{String.t() => result()}
  def results do
    if :ets.whereis(@table) == :undefined,
      do: %{},
      else: Map.new(:ets.tab2list(@table))
  end

  @doc "Checks these hosts in the background (cached ones only when `force`)."
  def check(hosts, force \\ false) do
    if Process.whereis(__MODULE__),
      do: GenServer.cast(__MODULE__, {:check, hosts, force}),
      else: :ok
  end

  @doc """
  For the certificate issuer: `:ok`, or why the CA would fail. When this
  server's addresses are unknown, nothing is assumed (`:ok`).
  """
  @spec precheck(String.t()) :: :ok | {:error, String.t()}
  def precheck(host) do
    case public_ips() do
      [] -> :ok
      public -> dns_verdict(host, resolve(host), public)
    end
  end

  # ── pure ───────────────────────────────────────────────────────────────────

  @doc "How a host's addresses relate to this server's."
  @spec classify([String.t()], [String.t()]) :: dns()
  def classify(_addresses, []), do: :unknown
  def classify([], _public), do: :missing

  def classify(addresses, public),
    do: if(Enum.any?(addresses, &(&1 in public)), do: :ok, else: :elsewhere)

  defp dns_verdict(host, addresses, public) do
    case classify(addresses, public) do
      :ok ->
        :ok

      :missing ->
        {:error, "#{host} has no DNS record yet; point an A record at #{Enum.join(public, ", ")}"}

      :elsewhere ->
        {:error,
         "#{host} points at #{Enum.join(addresses, ", ")}, not this server (#{Enum.join(public, ", ")})"}

      :unknown ->
        :ok
    end
  end

  # ── server ─────────────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    {:ok, %{running: MapSet.new(), fetch: opts[:fetch] || (&fetch/2)}}
  end

  @impl true
  def handle_cast({:check, hosts, force}, state) do
    now = System.system_time(:millisecond)

    due =
      for h <- Enum.uniq(hosts),
          is_binary(h),
          h != "",
          not String.contains?(h, "*"),
          not MapSet.member?(state.running, h),
          force or stale?(h, now),
          do: h

    me = self()

    for h <- due do
      Task.Supervisor.start_child(Envex.TaskSupervisor, fn ->
        send(me, {:checked, h, run(h, state.fetch)})
      end)
    end

    {:noreply, %{state | running: MapSet.union(state.running, MapSet.new(due))}}
  end

  @impl true
  def handle_info({:checked, host, result}, state) do
    :ets.insert(@table, {host, result})
    Phoenix.PubSub.broadcast(Envex.PubSub, @topic, {:domains, host})
    {:noreply, %{state | running: MapSet.delete(state.running, host)}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp stale?(host, now) do
    case :ets.lookup(@table, host) do
      [{_, %{checked_at: at}}] -> now - DateTime.to_unix(at, :millisecond) > @ttl_ms
      [] -> true
    end
  end

  # ── one check (in a task) ──────────────────────────────────────────────────

  @doc false
  def run(host, fetch) do
    public = public_ips()
    addresses = resolve(host)
    dns = classify(addresses, public)

    {reach, detail} =
      if dns in [:ok, :unknown] and addresses != [],
        do: reach(host, fetch),
        else: {:skipped, nil}

    %{
      host: host,
      checked_at: DateTime.utc_now() |> DateTime.truncate(:second),
      dns: dns,
      addresses: addresses,
      public: public,
      reach: reach,
      reach_detail: detail
    }
  end

  defp reach(host, fetch) do
    token = b64(18)
    answer = token <> "." <> b64(12)

    try do
      :ok = Envex.Certs.put_probe(host, token, answer)
      attempt(host, token, answer, fetch, 8)
    rescue
      e -> {:failed, Exception.message(e)}
    catch
      :exit, _ -> {:failed, "certificate service unavailable"}
    after
      try do
        Envex.Certs.delete_probe(host, token)
      catch
        :exit, _ -> :ok
      end
    end
  end

  # Envoy needs a moment to receive the answer: a few tries, 500 ms apart.
  defp attempt(host, token, answer, fetch, tries) do
    case fetch.("http://#{host}#{@probe_path}#{token}", host) do
      {:ok, ^answer} ->
        {:ok, nil}

      _not_yet when tries > 1 ->
        Process.sleep(500)
        attempt(host, token, answer, fetch, tries - 1)

      {:ok, _other_body} ->
        {:failed, "another server answered (a different proxy or CDN in front?)"}

      {:error, why} ->
        {:failed, why}
    end
  end

  @doc false
  def fetch(url, _host) do
    case Req.get(url,
           retry: false,
           redirect: false,
           decode_body: false,
           receive_timeout: 4_000,
           connect_options: [timeout: 3_000]
         ) do
      {:ok, %{status: 200, body: body}} -> {:ok, String.trim(to_string(body))}
      {:ok, %{status: s}} -> {:error, "HTTP #{s} instead of the check answer"}
      {:error, e} -> {:error, Exception.message(e)}
    end
  end

  # ── addresses ──────────────────────────────────────────────────────────────

  @doc "This server's public addresses (configured, or the console host's)."
  def public_ips do
    config = Application.get_env(:envex, __MODULE__, [])

    case config[:public_ips] do
      [_ | _] = ips -> ips
      # Loopback is never this server's public address.
      _ -> if h = config[:infer_from], do: Enum.reject(resolve(h), &loopback?/1), else: []
    end
  end

  @doc false
  def resolve(host) do
    for family <- [:inet, :inet6],
        {:ok, ips} <- [:inet.getaddrs(String.to_charlist(host), family)],
        ip <- ips,
        uniq: true,
        do: ip |> :inet.ntoa() |> to_string()
  end

  defp loopback?(ip), do: String.starts_with?(ip, "127.") or ip == "::1"

  defp b64(n), do: :crypto.strong_rand_bytes(n) |> Base.url_encode64(padding: false)
end
