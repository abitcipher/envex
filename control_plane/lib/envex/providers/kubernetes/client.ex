defmodule Envex.Providers.Kubernetes.Client do
  @moduledoc """
  Read-only Kubernetes API client (Req): list and watch.

  Connection, in this order:

    * `kubeconfig:` a kubeconfig file (`ENVEX_KUBECONFIG`), its current
      context: server, CA (`certificate-authority-data` or a file), and a
      bearer token or a client certificate;
    * in the cluster: `KUBERNETES_SERVICE_HOST`/`_PORT` and the pod's
      service account (token and CA under
      `/var/run/secrets/kubernetes.io/serviceaccount`). The token file is
      read again for every request, because the kubelet rotates it.
  """

  @sa_dir "/var/run/secrets/kubernetes.io/serviceaccount"

  @type t :: %{req: Req.Request.t(), token: (-> String.t() | nil), server: String.t()}

  @doc "A client from the options (`kubeconfig:`, `req_options:` for tests)."
  @spec new(keyword()) :: {:ok, t()} | {:error, String.t()}
  def new(opts \\ []) do
    with {:ok, conn} <- connection(opts) do
      req =
        Req.new(
          base_url: conn.server,
          retry: false,
          receive_timeout: 30_000,
          connect_options: [timeout: 5_000, transport_opts: conn.transport]
        )
        |> Req.merge(Keyword.get(opts, :req_options, []))

      {:ok, %{req: req, token: conn.token, server: conn.server}}
    end
  end

  @doc "Lists a collection: `{:ok, items, resource_version}`."
  def list(client, path, params \\ []) do
    case Req.get(client.req, url: path, headers: auth(client), params: params) do
      {:ok, %{status: 200, body: %{"items" => items} = body}} ->
        {:ok, items || [], get_in(body, ["metadata", "resourceVersion"])}

      {:ok, %{status: status, body: body}} ->
        {:error, {:http, status, message(body)}}

      {:error, e} ->
        {:error, e}
    end
  end

  @doc """
  Opens a watch from `resource_version`; events (newline-delimited JSON)
  arrive in the caller's mailbox (`Req.parse_message/2`). The server ends it
  after `timeout_s`, and the caller watches again.
  """
  def watch(client, path, resource_version, timeout_s \\ 300, extra \\ []) do
    params =
      extra ++
        [
          watch: 1,
          resourceVersion: resource_version,
          allowWatchBookmarks: true,
          timeoutSeconds: timeout_s
        ]

    case Req.get(client.req,
           url: path,
           headers: auth(client),
           params: params,
           into: :self,
           decode_body: false,
           receive_timeout: (timeout_s + 30) * 1000
         ) do
      {:ok, %{status: 200} = resp} -> {:ok, resp}
      {:ok, %{status: status}} -> {:error, {:http, status}}
      {:error, e} -> {:error, e}
    end
  end

  @doc "A JSON merge patch (the only write: an Ingress's status, opt-in)."
  def merge_patch(client, path, body) do
    case Req.patch(client.req,
           url: path,
           headers: [{"content-type", "application/merge-patch+json"} | auth(client)],
           body: Jason.encode!(body)
         ) do
      {:ok, %{status: s}} when s in 200..299 -> :ok
      {:ok, %{status: status, body: body}} -> {:error, {:http, status, message(body)}}
      {:error, e} -> {:error, e}
    end
  end

  defp auth(client) do
    case client.token.() do
      nil -> []
      token -> [{"authorization", "Bearer " <> token}]
    end
  end

  defp message(%{"message" => m}) when is_binary(m), do: m
  defp message(body) when is_binary(body), do: String.slice(body, 0, 200)
  defp message(body), do: inspect(body, limit: 5)

  # ── connection ─────────────────────────────────────────────────────────────

  defp connection(opts) do
    cond do
      opts[:server] ->
        # Tests: a plain URL, no TLS settings.
        {:ok, %{server: opts[:server], transport: [], token: fn -> opts[:token] end}}

      path = opts[:kubeconfig] ->
        kubeconfig(path)

      System.get_env("KUBERNETES_SERVICE_HOST") ->
        in_cluster()

      true ->
        {:error,
         "no cluster: set ENVEX_KUBECONFIG, or run envex in the cluster (KUBERNETES_SERVICE_HOST)"}
    end
  end

  defp in_cluster do
    host = System.get_env("KUBERNETES_SERVICE_HOST")
    port = System.get_env("KUBERNETES_SERVICE_PORT", "443")
    host = if String.contains?(host, ":"), do: "[#{host}]", else: host
    token_file = Path.join(@sa_dir, "token")

    with {:ok, ca} <- read_pem_certs(Path.join(@sa_dir, "ca.crt")) do
      {:ok,
       %{
         server: "https://#{host}:#{port}",
         transport: [verify: :verify_peer, cacerts: ca],
         token: fn -> read_token(token_file) end
       }}
    end
  end

  defp read_token(file) do
    case File.read(file) do
      {:ok, t} -> String.trim(t)
      {:error, _} -> nil
    end
  end

  @doc false
  def kubeconfig(path) do
    with {:ok, text} <- read(path, "kubeconfig"),
         {:ok, %{} = doc} <- yaml(text),
         {:ok, ctx} <- current(doc, "contexts", doc["current-context"], "context"),
         {:ok, cluster} <- current(doc, "clusters", ctx["cluster"], "cluster"),
         {:ok, user} <- user(doc, ctx["user"]),
         server when is_binary(server) <- cluster["server"] || {:error, "cluster has no server"},
         {:ok, verify} <- verify(cluster, Path.dirname(path)),
         {:ok, cert_opts} <- client_cert(user, Path.dirname(path)) do
      token = user["token"]

      {:ok,
       %{
         server: String.trim_trailing(server, "/"),
         transport: verify ++ cert_opts,
         token: fn -> token end
       }}
    end
  end

  defp yaml(text) do
    case YamlElixir.read_from_string(text) do
      {:ok, %{} = doc} -> {:ok, doc}
      _ -> {:error, "kubeconfig is not valid YAML"}
    end
  end

  defp current(doc, section, name, what) do
    case Enum.find(doc[section] || [], &(&1["name"] == name)) do
      %{^what => %{} = v} -> {:ok, v}
      _ -> {:error, "kubeconfig: no #{what} #{inspect(name)}"}
    end
  end

  defp user(_doc, nil), do: {:ok, %{}}

  defp user(doc, name) do
    case Enum.find(doc["users"] || [], &(&1["name"] == name)) do
      %{"user" => %{"exec" => _}} ->
        {:error,
         "kubeconfig: user #{name} needs an exec plugin; use a token or a client certificate"}

      %{"user" => %{} = u} ->
        {:ok, u}

      _ ->
        {:ok, %{}}
    end
  end

  defp verify(%{"insecure-skip-tls-verify" => true}, _dir), do: {:ok, [verify: :verify_none]}

  defp verify(cluster, dir) do
    cond do
      data = cluster["certificate-authority-data"] ->
        with {:ok, pem} <- b64(data), {:ok, ca} <- pem_certs(pem) do
          {:ok, [verify: :verify_peer, cacerts: ca]}
        end

      file = cluster["certificate-authority"] ->
        with {:ok, ca} <- read_pem_certs(Path.expand(file, dir)) do
          {:ok, [verify: :verify_peer, cacerts: ca]}
        end

      true ->
        {:ok, [verify: :verify_peer, cacerts: :public_key.cacerts_get()]}
    end
  end

  defp client_cert(user, dir) do
    with {:ok, cert} <- pem_field(user, "client-certificate", dir),
         {:ok, key} <- pem_field(user, "client-key", dir) do
      case {cert, key} do
        {nil, nil} ->
          {:ok, []}

        {c, k} when is_binary(c) and is_binary(k) ->
          with {:ok, [der | _]} <- pem_certs(c), {:ok, key} <- pem_key(k) do
            {:ok, [cert: der, key: key]}
          end

        _ ->
          {:error, "kubeconfig: client certificate without its key (or the reverse)"}
      end
    end
  end

  defp pem_field(user, name, dir) do
    cond do
      data = user[name <> "-data"] -> b64(data)
      file = user[name] -> read(Path.expand(file, dir), name)
      true -> {:ok, nil}
    end
  end

  defp read_pem_certs(path) do
    with {:ok, pem} <- read(path, "CA file"), do: pem_certs(pem)
  end

  defp pem_certs(pem) do
    case for({:Certificate, der, _} <- :public_key.pem_decode(pem), do: der) do
      [] -> {:error, "no certificate in the PEM data"}
      ders -> {:ok, ders}
    end
  end

  defp pem_key(pem) do
    case :public_key.pem_decode(pem) do
      [{type, der, :not_encrypted} | _]
      when type in [:RSAPrivateKey, :ECPrivateKey, :PrivateKeyInfo] ->
        {:ok, {type, der}}

      _ ->
        {:error, "kubeconfig: the client key is not an unencrypted PEM key"}
    end
  end

  defp b64(data) do
    case Base.decode64(String.replace(data, ~r/\s/, "")) do
      {:ok, v} -> {:ok, v}
      :error -> {:error, "kubeconfig: invalid base64 data"}
    end
  end

  defp read(path, what) do
    case File.read(path) do
      {:ok, v} -> {:ok, v}
      {:error, r} -> {:error, "cannot read #{what} #{path}: #{:file.format_error(r)}"}
    end
  end
end
