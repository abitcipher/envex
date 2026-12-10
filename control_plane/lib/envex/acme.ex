defmodule Envex.Acme do
  @moduledoc """
  Minimal ACME v2 client (RFC 8555): account, order, HTTP-01, finalize and
  download. Only what envex needs; every function returns `{:ok, _}` or
  `{:error, reason}` where `reason` is a short human-readable string.

  Requests are JWS-signed with the account key (EC P-256). A fresh nonce is
  fetched for every request, and a `badNonce` answer is retried once, so no
  nonce state is threaded through callers.
  """

  defstruct [:directory, :jwk, :kid, req_options: []]

  @type t :: %__MODULE__{}

  @doc """
  Reads the ACME directory. Options: `:cacertfile` (trust a private ACME CA,
  e.g. Pebble in tests), `:req_options` (merged into every request).
  """
  def new(directory_url, jwk, opts \\ []) do
    req_options =
      [retry: false, receive_timeout: 15_000, decode_body: false] ++
        tls_options(opts[:cacertfile]) ++ Keyword.get(opts, :req_options, [])

    acme = %__MODULE__{jwk: jwk, req_options: req_options}

    with {:ok, %{status: 200, body: body}} <- request(acme, :get, directory_url),
         {:ok, dir} <- Jason.decode(body) do
      {:ok, %{acme | directory: dir}}
    else
      {:ok, %{status: s}} -> {:error, "ACME directory answered HTTP #{s}"}
      {:error, reason} -> {:error, describe(reason)}
    end
  end

  defp tls_options(file) when file in [nil, ""], do: []

  defp tls_options(file),
    do: [connect_options: [transport_opts: [cacertfile: String.to_charlist(file)]]]

  @doc "A new account key (EC P-256)."
  def generate_key, do: JOSE.JWK.generate_key({:ec, "P-256"})

  def key_to_pem(jwk), do: jwk |> JOSE.JWK.to_pem() |> elem(1)
  def key_from_pem(pem), do: JOSE.JWK.from_pem(pem)

  @doc "Registers the account (or finds the existing one for this key)."
  def register(acme, email \\ nil) do
    payload =
      %{"termsOfServiceAgreed" => true}
      |> then(&if(email in [nil, ""], do: &1, else: Map.put(&1, "contact", ["mailto:" <> email])))

    case post(acme, acme.directory["newAccount"], payload, :jwk) do
      {:ok, %{status: s} = resp} when s in [200, 201] ->
        {:ok, %{acme | kid: header(resp, "location")}}

      other ->
        failure("account registration", other)
    end
  end

  @doc "Creates an order for `hosts`. Returns `{:ok, order_url, order}`."
  def new_order(acme, hosts) do
    payload = %{"identifiers" => Enum.map(hosts, &%{"type" => "dns", "value" => &1})}

    case post(acme, acme.directory["newOrder"], payload) do
      {:ok, %{status: 201} = resp} -> {:ok, header(resp, "location"), json(resp)}
      other -> failure("new order", other)
    end
  end

  @doc "POST-as-GET a resource (authorization, order, challenge) as JSON."
  def fetch(acme, url) do
    case post(acme, url, :get) do
      {:ok, %{status: 200} = resp} -> {:ok, json(resp)}
      other -> failure("fetch #{url}", other)
    end
  end

  @doc "The HTTP-01 challenge of an authorization, if offered."
  def http01(%{"challenges" => challenges}) do
    case Enum.find(challenges, &(&1["type"] == "http-01")) do
      nil -> {:error, "the ACME server offered no http-01 challenge"}
      ch -> {:ok, ch}
    end
  end

  @doc "What the HTTP-01 resource must contain: `<token>.<account key thumbprint>`."
  def key_authorization(acme, token), do: token <> "." <> JOSE.JWK.thumbprint(acme.jwk)

  @doc "Tells the ACME server the challenge is ready to be validated."
  def respond(acme, challenge_url) do
    case post(acme, challenge_url, %{}) do
      {:ok, %{status: 200}} -> :ok
      other -> failure("challenge response", other)
    end
  end

  @doc """
  Polls a resource until its status is no longer `pending`/`processing`
  (or `ready` when waiting for an order to become valid).
  """
  def poll(acme, url, wait_while, timeout_ms \\ 60_000, interval_ms \\ 1_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_poll(acme, url, wait_while, deadline, interval_ms)
  end

  defp do_poll(acme, url, wait_while, deadline, interval_ms) do
    with {:ok, %{"status" => status} = res} <- fetch(acme, url) do
      cond do
        status not in wait_while ->
          {:ok, res}

        System.monotonic_time(:millisecond) > deadline ->
          {:error, "timed out while #{url} was #{status}"}

        true ->
          Process.sleep(interval_ms)
          do_poll(acme, url, wait_while, deadline, interval_ms)
      end
    end
  end

  @doc "Submits the CSR (DER) for a ready order."
  def finalize(acme, order, csr_der) do
    case post(acme, order["finalize"], %{"csr" => Base.url_encode64(csr_der, padding: false)}) do
      {:ok, %{status: 200}} -> :ok
      other -> failure("finalize", other)
    end
  end

  @doc "Downloads the certificate chain (PEM) of a valid order."
  def download(acme, cert_url) do
    case post(acme, cert_url, :get, :kid, [{"accept", "application/pem-certificate-chain"}]) do
      {:ok, %{status: 200, body: pem}} -> {:ok, pem}
      other -> failure("certificate download", other)
    end
  end

  @doc "A short description of an ACME problem document."
  def problem(%{"type" => type} = p) do
    detail = p["detail"] || ""
    sub = for(s <- p["subproblems"] || [], do: s["detail"]) |> Enum.reject(&is_nil/1)

    Enum.join(
      [String.replace_prefix(type, "urn:ietf:params:acme:error:", "") <> ": " <> detail | sub],
      "; "
    )
  end

  def problem(_), do: "unknown error"

  # ── transport ──────────────────────────────────────────────────────────────

  defp post(acme, url, payload, key \\ :kid, extra_headers \\ [], retried \\ false) do
    with {:ok, nonce} <- nonce(acme) do
      body = sign(acme, url, nonce, payload, key)

      case request(acme, :post, url,
             body: Jason.encode!(body),
             headers: [{"content-type", "application/jose+json"} | extra_headers]
           ) do
        {:ok, %{status: 400} = resp} when not retried ->
          if match?(%{"type" => "urn:ietf:params:acme:error:badNonce"}, safe_json(resp)),
            do: post(acme, url, payload, key, extra_headers, true),
            else: {:ok, resp}

        other ->
          other
      end
    end
  end

  defp sign(acme, url, nonce, payload, key) do
    protected =
      %{"alg" => "ES256", "nonce" => nonce, "url" => url}
      |> Map.merge(
        case key do
          :jwk -> %{"jwk" => acme.jwk |> JOSE.JWK.to_public_map() |> elem(1)}
          :kid -> %{"kid" => acme.kid}
        end
      )

    plain = if payload == :get, do: "", else: Jason.encode!(payload)
    {_, jws} = JOSE.JWS.sign(acme.jwk, plain, protected)
    jws
  end

  defp nonce(acme) do
    case request(acme, :head, acme.directory["newNonce"]) do
      {:ok, resp} when resp.status in [200, 204] ->
        case header(resp, "replay-nonce") do
          nil -> {:error, "the ACME server sent no nonce"}
          n -> {:ok, n}
        end

      {:ok, %{status: s}} ->
        {:error, "newNonce answered HTTP #{s}"}

      {:error, reason} ->
        {:error, describe(reason)}
    end
  end

  defp request(acme, method, url, opts \\ []) do
    Req.request([method: method, url: url] ++ opts ++ acme.req_options)
  end

  defp header(resp, name), do: resp |> Req.Response.get_header(name) |> List.first()

  defp json(%{body: body}), do: Jason.decode!(body)

  defp safe_json(%{body: body}) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, map} -> map
      _ -> nil
    end
  end

  defp safe_json(_), do: nil

  defp failure(step, {:ok, %{status: s} = resp}),
    do: {:error, "#{step}: HTTP #{s}: #{problem(safe_json(resp))}"}

  defp failure(step, {:error, reason}), do: {:error, "#{step}: #{describe(reason)}"}

  defp describe(%{__exception__: true} = e), do: Exception.message(e)
  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: inspect(reason)
end
