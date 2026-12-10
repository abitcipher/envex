defmodule Envex.Certs.Issuer do
  @moduledoc """
  Issues one certificate for one host with ACME HTTP-01:

  1. order → authorization → challenge token;
  2. `publish.({:put, host, token, key_authorization})`: the control plane
     adds the answer to the IR, and Envoy serves it on every HTTP entrypoint;
  3. self-check: fetch the answer through Envoy, as the CA will, so a
     routing problem is reported here instead of burning a failed validation
     (Let's Encrypt allows only 5 per host per hour);
  4. ask the CA to validate, wait, then `publish.({:delete, host})`;
  5. finalize with a fresh key's CSR, download and store the chain.

  Runs in a task; it blocks on network I/O and never touches shared state
  except through `publish`.
  """

  require Logger

  alias Envex.{Acme, Certs.Store}

  @type config :: %{
          directory: String.t(),
          email: String.t() | nil,
          cacertfile: String.t() | nil,
          dir: Path.t(),
          probe_url: String.t()
        }

  @spec issue(String.t(), config(), (term() -> any())) ::
          {:ok, Envex.Certs.Cert.t()} | {:error, String.t()}
  def issue(host, config, publish) do
    Logger.info("acme: ordering a certificate for #{host}")

    # A domain that doesn't point here would only fail validation, and
    # failures count against the CA's rate limits.
    with :ok <- Envex.Domains.precheck(host),
         {:ok, acme} <-
           Acme.new(config.directory, Store.account_key(config.dir),
             cacertfile: config.cacertfile
           ),
         {:ok, acme} <- Acme.register(acme, config.email),
         {:ok, order_url, order} <- Acme.new_order(acme, [host]),
         :ok <- authorize_all(acme, host, order["authorizations"], config, publish),
         {:ok, %{"status" => "ready"} = order} <- order_state(acme, order_url, ["pending"]),
         {key, key_pem} = Store.new_key(),
         :ok <- Acme.finalize(acme, order, Store.csr(key, [host])),
         {:ok, %{"status" => "valid"} = order} <-
           order_state(acme, order_url, ["ready", "processing"]),
         {:ok, chain} <- Acme.download(acme, order["certificate"]),
         {:ok, cert} <-
           Store.write(config.dir, host, chain, key_pem, %{directory: config.directory}) do
      Logger.info("acme: issued #{host} (serial #{cert.serial}, until #{cert.not_after})")
      {:ok, cert}
    else
      {:ok, %{"status" => status} = order} ->
        {:error, "order ended #{status}: #{Acme.problem(order["error"])}"}

      {:error, reason} ->
        Logger.warning("acme: #{host}: #{reason}")
        {:error, reason}
    end
  end

  defp order_state(acme, url, wait_while), do: Acme.poll(acme, url, wait_while, 90_000)

  defp authorize_all(acme, host, urls, config, publish) do
    Enum.reduce_while(urls, :ok, fn url, :ok ->
      case authorize(acme, host, url, config, publish) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp authorize(acme, host, url, config, publish) do
    with {:ok, authz} <- Acme.fetch(acme, url) do
      case authz["status"] do
        # Authorizations are cached by the CA for a while; nothing to prove.
        "valid" -> :ok
        "pending" -> prove(acme, host, url, authz, config, publish)
        other -> {:error, "authorization is #{other}"}
      end
    end
  end

  defp prove(acme, host, url, authz, config, publish) do
    with {:ok, ch} <- Acme.http01(authz) do
      key_auth = Acme.key_authorization(acme, ch["token"])
      publish.({:put, host, ch["token"], key_auth})

      try do
        with :ok <- self_check(config.probe_url, host, ch["token"], key_auth),
             :ok <- Acme.respond(acme, ch["url"]),
             {:ok, authz} <- Acme.poll(acme, url, ["pending"]) do
          case authz["status"] do
            "valid" ->
              :ok

            status ->
              failed = Enum.find(authz["challenges"], &(&1["type"] == "http-01")) || %{}
              {:error, "validation #{status}: #{Acme.problem(failed["error"])}"}
          end
        end
      after
        publish.({:delete, host})
      end
    end
  end

  @self_check_timeout_ms 20_000

  @doc false
  def self_check(probe_url, host, token, key_auth, timeout_ms \\ @self_check_timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    url = String.trim_trailing(probe_url, "/") <> "/.well-known/acme-challenge/" <> token
    do_self_check(url, host, key_auth, deadline)
  end

  defp do_self_check(url, host, key_auth, deadline) do
    result =
      Req.get(url,
        headers: [{"host", host}],
        retry: false,
        redirect: false,
        receive_timeout: 2_000,
        decode_body: false
      )

    case result do
      {:ok, %{status: 200, body: ^key_auth}} ->
        :ok

      other ->
        if System.monotonic_time(:millisecond) > deadline do
          got =
            case other do
              {:ok, %{status: s}} -> "HTTP #{s}"
              {:error, e} -> Exception.message(e)
            end

          {:error,
           "self-check failed: Envoy did not serve the challenge for #{host} (last answer: #{got})"}
        else
          Process.sleep(250)
          do_self_check(url, host, key_auth, deadline)
        end
    end
  end
end
