defmodule Envex.OIDC do
  @moduledoc """
  Single sign-on with an OpenID Connect provider (Authelia, Keycloak,
  Authentik, Google Workspace, Entra ID…), the authorization code flow
  with PKCE.

  Configured from the environment (see `config/runtime.exs`):

    * `ENVEX_OIDC_ISSUER`, `ENVEX_OIDC_CLIENT_ID`, `ENVEX_OIDC_CLIENT_SECRET`
    * `ENVEX_OIDC_ROLES`: which IdP groups get which role, e.g.
      `envex-admins=admin,ops=operator,staff=viewer`. A user gets the highest
      role of their groups; a user in none of them is refused.
    * optional `ENVEX_OIDC_NAME` (the button: "Sign in with …"),
      `ENVEX_OIDC_GROUPS_CLAIM` (default `groups`), `ENVEX_OIDC_SCOPES`.

  envex keeps no record of these users: the session carries their name and
  groups, and the role is worked out again from the groups on every check,
  so changing `ENVEX_OIDC_ROLES` takes effect at once. Sessions last
  `session_max_age_s/0` (shorter than for local users, because removing a
  user at the IdP can't reach a session already open here).

  The provider's metadata and keys are cached for an hour; unknown key ids
  fetch the keys again (key rotation).
  """

  require Logger

  alias Envex.Auth.Role

  @session_max_age_s 12 * 3600
  @cache_ttl_s 3600
  @algs ~w(RS256 RS384 RS512 PS256 PS384 PS512 ES256 ES384 ES512 EdDSA)
  @skew_s 60
  @max_groups 64

  def session_max_age_s, do: @session_max_age_s

  defp config, do: Application.get_env(:envex, __MODULE__, [])

  @doc "Is single sign-on configured (issuer, client id and a role mapping)?"
  def enabled? do
    c = config()
    present?(c[:issuer]) and present?(c[:client_id]) and roles() != %{}
  end

  defp present?(v), do: is_binary(v) and v != ""

  def issuer, do: config()[:issuer] |> to_string() |> String.trim_trailing("/")
  def client_id, do: config()[:client_id]
  def name, do: config()[:name] || "single sign-on"
  defp groups_claim, do: config()[:groups_claim] || "groups"
  defp scopes, do: config()[:scopes] || "openid profile email groups"
  defp req_options, do: config()[:req_options] || []

  @doc "Where the provider sends the browser back."
  def redirect_uri, do: Envex.SignIn.console_url() <> "/auth/oidc/callback"

  @doc """
  The group → role mapping from `ENVEX_OIDC_ROLES` (`group=role,…`).
  Entries with an unknown role are ignored (and logged once at boot by
  `check_config/0`).
  """
  def roles, do: parse_roles(config()[:roles])

  @doc false
  def parse_roles(spec) when is_binary(spec) do
    for entry <- String.split(spec, ",", trim: true),
        [group, role] <- [entry |> String.split("=", parts: 2) |> Enum.map(&String.trim/1)],
        group != "",
        {:ok, role} <- [Role.cast(role)],
        into: %{},
        do: {group, role}
  end

  def parse_roles(_), do: %{}

  @doc "Logs configuration mistakes (at boot)."
  def check_config do
    spec = config()[:roles]

    if present?(config()[:issuer]) do
      cond do
        roles() == %{} ->
          Logger.warning("OIDC: ENVEX_OIDC_ROLES maps no group to a role; single sign-on is off")

        length(String.split(spec, ",", trim: true)) != map_size(roles()) ->
          Logger.warning("OIDC: some ENVEX_OIDC_ROLES entries aren't group=admin|operator|viewer")

        true ->
          :ok
      end
    end
  end

  @doc "The highest role any of `groups` maps to, or `nil`."
  @spec role_for([String.t()], map()) :: Role.t() | nil
  def role_for(groups, roles \\ roles()) do
    groups
    |> Enum.map(&Map.get(roles, &1))
    |> Enum.reject(&is_nil/1)
    |> Enum.max_by(&rank/1, fn -> nil end)
  end

  defp rank(role), do: Enum.find_index(Role.all(), &(&1 == role))

  @doc """
  Starts a sign-in: the provider URL to send the browser to, and the values
  to keep in the session until the callback (`state`, `nonce`, PKCE
  verifier).
  """
  @spec authorize() :: {:ok, String.t(), map()} | {:error, String.t()}
  def authorize do
    with {:ok, meta} <- metadata() do
      flow = %{"state" => random(), "nonce" => random(), "verifier" => random(48)}

      query =
        URI.encode_query(%{
          "response_type" => "code",
          "client_id" => client_id(),
          "redirect_uri" => redirect_uri(),
          "scope" => scopes(),
          "state" => flow["state"],
          "nonce" => flow["nonce"],
          "code_challenge" => challenge(flow["verifier"]),
          "code_challenge_method" => "S256"
        })

      {:ok, meta["authorization_endpoint"] <> "?" <> query, flow}
    end
  end

  @doc "S256 PKCE challenge of a verifier."
  def challenge(verifier),
    do: :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)

  @doc """
  Finishes a sign-in: checks `state`, swaps the code for tokens, verifies
  the ID token (signature, issuer, audience, expiry, nonce) and reads the
  user's name and groups (from the ID token and the userinfo endpoint).

  Returns `{:ok, %{sub:, name:, groups:, role:}}`; `{:error, :no_role, name}`
  for a user in none of the mapped groups; `{:error, message}` otherwise.
  """
  def callback(%{"error" => error} = params, _flow),
    do: {:error, "The provider refused: " <> (params["error_description"] || error)}

  def callback(%{"code" => code, "state" => state}, %{"state" => expected} = flow)
      when is_binary(code) and is_binary(state) and is_binary(expected) do
    with :ok <- same(state, expected, "The sign-in expired or came from elsewhere. Try again."),
         {:ok, meta} <- metadata(),
         {:ok, tokens} <- exchange(meta, code, flow["verifier"]),
         {:ok, claims} <- verify_id_token(meta, tokens["id_token"], flow["nonce"]),
         {:ok, claims} <- with_userinfo(meta, tokens["access_token"], claims) do
      identity(claims)
    end
  end

  def callback(_params, _flow),
    do: {:error, "The sign-in expired or came from elsewhere. Try again."}

  defp same(a, b, msg),
    do: if(Plug.Crypto.secure_compare(a, b), do: :ok, else: {:error, msg})

  @doc false
  # Name, groups and role from verified claims.
  def identity(%{"sub" => sub} = claims) when is_binary(sub) and sub != "" do
    name =
      Enum.find_value(~w(preferred_username email name), sub, fn k ->
        v = claims[k]
        if is_binary(v) and v != "", do: v
      end)

    groups = claims |> Map.get(groups_claim()) |> groups()

    case role_for(groups) do
      nil -> {:error, :no_role, name}
      role -> {:ok, %{sub: sub, name: name, groups: groups, role: role}}
    end
  end

  def identity(_), do: {:error, "The provider sent no user id (sub)."}

  defp groups(list) when is_list(list),
    do:
      list
      |> Enum.filter(
        &(is_binary(&1) and byte_size(&1) <= 128 and not String.match?(&1, ~r/[[:cntrl:],]/u))
      )
      |> Enum.take(@max_groups)

  defp groups(one) when is_binary(one), do: groups(String.split(one, ~r/[\s,]+/, trim: true))
  defp groups(_), do: []

  @doc """
  Changes when the provider or client changes: sessions from another
  configuration stop counting.
  """
  def version do
    :crypto.hash(:sha256, ["envex-oidc:", issuer(), 0, client_id() || ""])
    |> binary_part(0, 12)
    |> Base.url_encode64(padding: false)
  end

  # --- provider ---------------------------------------------------------

  defp exchange(meta, code, verifier) do
    form = [
      grant_type: "authorization_code",
      code: code,
      redirect_uri: redirect_uri(),
      code_verifier: verifier
    ]

    case request(:post, meta["token_endpoint"],
           form: form,
           headers: [{"authorization", basic_auth()}]
         ) do
      {:ok, %{"id_token" => id_token} = tokens} when is_binary(id_token) ->
        {:ok, tokens}

      {:ok, _} ->
        {:error, "The provider sent no ID token."}

      {:error, msg} ->
        {:error, "Could not finish signing in with the provider: " <> msg}
    end
  end

  # RFC 6749 2.3.1: id and secret are form-encoded before Basic.
  defp basic_auth do
    enc = &URI.encode_www_form(&1 || "")
    "Basic " <> Base.encode64(enc.(client_id()) <> ":" <> enc.(config()[:client_secret]))
  end

  @doc false
  def verify_id_token(meta, token, nonce) when is_binary(token) do
    with {:ok, kid} <- peek_kid(token),
         {:ok, jwk} <- key(meta, kid),
         {true, %JOSE.JWT{fields: claims}, _} <- JOSE.JWT.verify_strict(jwk, @algs, token),
         :ok <- check_claims(claims, nonce) do
      {:ok, claims}
    else
      {:error, _} = e -> e
      _ -> {:error, "The provider's ID token has a bad signature."}
    end
  rescue
    _ -> {:error, "The provider's ID token is malformed."}
  end

  def verify_id_token(_, _, _), do: {:error, "The provider sent no ID token."}

  defp peek_kid(token) do
    case JOSE.JWS.peek_protected(token) |> Jason.decode() do
      {:ok, %{"alg" => alg} = header} when alg in @algs -> {:ok, header["kid"]}
      {:ok, _} -> {:error, "The provider signs ID tokens with an algorithm envex doesn't accept."}
      _ -> {:error, "The provider's ID token is malformed."}
    end
  end

  defp check_claims(claims, nonce) do
    now = System.system_time(:second)
    aud = List.wrap(claims["aud"])

    cond do
      claims["iss"] != issuer() ->
        {:error, "The ID token comes from another issuer."}

      client_id() not in aud ->
        {:error, "The ID token is for another client."}

      length(aud) > 1 and claims["azp"] != client_id() ->
        {:error, "The ID token is for another client."}

      not (is_integer(claims["exp"]) and claims["exp"] > now - @skew_s) ->
        {:error, "The ID token has expired. Check the server clocks."}

      is_integer(claims["iat"]) and claims["iat"] > now + @skew_s ->
        {:error, "The ID token is from the future. Check the server clocks."}

      not (is_binary(nonce) and is_binary(claims["nonce"]) and
               Plug.Crypto.secure_compare(claims["nonce"], nonce)) ->
        {:error, "The sign-in expired or came from elsewhere. Try again."}

      true ->
        :ok
    end
  end

  # Authelia and others put groups only in userinfo. Its `sub` must match.
  defp with_userinfo(%{"userinfo_endpoint" => url}, access, claims)
       when is_binary(url) and is_binary(access) do
    case request(:get, url, headers: [{"authorization", "Bearer " <> access}]) do
      {:ok, %{"sub" => sub} = info} when sub == :erlang.map_get("sub", claims) ->
        {:ok, Map.merge(info, claims, fn _k, from_info, _ -> from_info end)}

      {:ok, _} ->
        {:error, "The provider's userinfo is for another user."}

      {:error, msg} ->
        {:error, "Could not read the user's groups from the provider: " <> msg}
    end
  end

  defp with_userinfo(_meta, _access, claims), do: {:ok, claims}

  @doc "The provider's metadata (discovery), cached."
  def metadata do
    cached({:meta, issuer()}, fn ->
      url = issuer() <> "/.well-known/openid-configuration"

      case request(:get, url, []) do
        {:ok, %{"issuer" => iss} = meta} ->
          if String.trim_trailing(iss, "/") == issuer() and
               is_binary(meta["authorization_endpoint"]) and is_binary(meta["token_endpoint"]) and
               is_binary(meta["jwks_uri"]),
             do: {:ok, meta},
             else: {:error, "The provider's discovery document doesn't match ENVEX_OIDC_ISSUER."}

        {:ok, _} ->
          {:error, "The provider's discovery document is not valid."}

        {:error, msg} ->
          {:error, "Could not reach the sign-in provider: " <> msg}
      end
    end)
  end

  defp key(meta, kid) do
    with {:ok, keys} <- jwks(meta, false) do
      case pick(keys, kid) do
        nil ->
          # A new key at the provider: fetch again (at most once a minute).
          with {:ok, keys} <- jwks(meta, true),
               %JOSE.JWK{} = jwk <- pick(keys, kid) || {:error, "No provider key fits."} do
            {:ok, jwk}
          end

        jwk ->
          {:ok, jwk}
      end
    end
  end

  defp pick(keys, kid) do
    keys
    |> Enum.filter(&(&1["use"] in [nil, "sig"] and (is_nil(kid) or &1["kid"] == kid)))
    |> case do
      [k | _] -> JOSE.JWK.from_map(k)
      [] -> nil
    end
  end

  defp jwks(meta, refresh?) do
    k = {:jwks, meta["jwks_uri"]}

    if refresh? and age(k) > 60, do: :persistent_term.erase({__MODULE__, k})

    cached(k, fn ->
      case request(:get, meta["jwks_uri"], []) do
        {:ok, %{"keys" => keys}} when is_list(keys) -> {:ok, keys}
        {:ok, _} -> {:error, "The provider's key set is not valid."}
        {:error, msg} -> {:error, "Could not fetch the provider's keys: " <> msg}
      end
    end)
  end

  defp cached(k, fun) do
    now = System.system_time(:second)

    case :persistent_term.get({__MODULE__, k}, nil) do
      {at, value} when now - at < @cache_ttl_s ->
        {:ok, value}

      _ ->
        with {:ok, value} <- fun.() do
          :persistent_term.put({__MODULE__, k}, {now, value})
          {:ok, value}
        end
    end
  end

  defp age(k) do
    case :persistent_term.get({__MODULE__, k}, nil) do
      {at, _} -> System.system_time(:second) - at
      nil -> :infinity
    end
  end

  @doc false
  def forget_cache do
    for {{__MODULE__, _} = k, _} <- :persistent_term.get(), do: :persistent_term.erase(k)
    :ok
  end

  defp request(method, url, opts) do
    opts = [method: method, url: url, retry: false, receive_timeout: 10_000] ++ opts

    case Req.request(opts ++ req_options()) do
      {:ok, %{status: 200, body: body}} when is_map(body) ->
        {:ok, body}

      # e.g. application/jwk-set+json, which Req leaves undecoded.
      {:ok, %{status: 200, body: body}} when is_binary(body) ->
        case Jason.decode(body) do
          {:ok, map} when is_map(map) -> {:ok, map}
          _ -> {:error, "not JSON"}
        end

      {:ok, %{status: status, body: body}} ->
        detail = if is_map(body), do: body["error_description"] || body["error"]
        {:error, "HTTP #{status}" <> if(detail, do: " (#{detail})", else: "")}

      {:error, e} ->
        {:error, Exception.message(e)}
    end
  end

  defp random(bytes \\ 24),
    do: :crypto.strong_rand_bytes(bytes) |> Base.url_encode64(padding: false)
end
