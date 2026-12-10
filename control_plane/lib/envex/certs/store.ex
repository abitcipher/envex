defmodule Envex.Certs.Store do
  @moduledoc """
  Certificates on disk, in a directory shared read-only with Envoy:

      <dir>/<host>/<serial>/fullchain.pem   0640, group = Envoy's (setgid dir)
      <dir>/<host>/<serial>/privkey.pem     0640
      <dir>/<host>/<serial>/meta.json       issuing ACME directory
      <dir>/.acme/account.pem               0600, never readable by Envoy

  Each issuance gets a new `<serial>` directory, so the paths in the IR change
  and Envoy reloads the secret (SDS) instead of reading a half-written file.
  The two newest versions per host are kept.
  """

  alias Envex.Certs.Cert

  @keep 2

  @doc """
  Gives `path` Envoy's group when `ENVEX_CERTS_GID` is set: where the
  certificate directory isn't already setgid with that group (a Kubernetes
  subPath volume). The control plane must be in the group (`fsGroup`).
  """
  def share!(path) do
    case Application.get_env(:envex, Envex.Certs, [])[:gid] do
      gid when is_integer(gid) -> File.chgrp!(path, gid)
      _ -> :ok
    end
  end

  @doc "Loads the newest valid certificate of every host."
  @spec load_all(Path.t()) :: %{String.t() => Cert.t()}
  def load_all(dir) do
    case File.ls(dir) do
      {:ok, hosts} ->
        for host <- hosts,
            not String.starts_with?(host, "."),
            cert = newest(Path.join(dir, host), host),
            into: %{},
            do: {host, cert}

      {:error, _} ->
        %{}
    end
  end

  defp newest(host_dir, host) do
    with {:ok, versions} <- File.ls(host_dir) do
      versions
      |> Enum.map(&read(Path.join(host_dir, &1), host))
      |> Enum.reject(&is_nil/1)
      |> Enum.max_by(&DateTime.to_unix(&1.not_after), fn -> nil end)
    else
      _ -> nil
    end
  end

  @doc "Reads one version directory; `nil` if incomplete or unreadable."
  def read(version_dir, host) do
    chain = Path.join(version_dir, "fullchain.pem")
    key = Path.join(version_dir, "privkey.pem")

    with true <- File.exists?(key),
         {:ok, pem} <- File.read(chain),
         {:ok, cert} <- X509.Certificate.from_pem(pem) do
      %{Cert.from_x509(cert, host, chain, key) | directory: read_meta(version_dir)["directory"]}
    else
      _ -> nil
    end
  end

  defp read_meta(version_dir) do
    with {:ok, json} <- File.read(Path.join(version_dir, "meta.json")),
         {:ok, %{} = meta} <- Jason.decode(json) do
      meta
    else
      _ -> %{}
    end
  end

  @doc "Writes a new version for `host` and prunes old ones."
  @spec write(Path.t(), String.t(), binary(), binary(), map()) ::
          {:ok, Cert.t()} | {:error, String.t()}
  def write(dir, host, chain_pem, key_pem, meta \\ %{}) do
    with {:ok, cert} <- X509.Certificate.from_pem(chain_pem) do
      serial = cert |> X509.Certificate.serial() |> Integer.to_string(16) |> String.downcase()
      version_dir = Path.join([dir, host, serial])
      tmp = version_dir <> ".tmp"
      File.rm_rf!(tmp)
      File.mkdir_p!(tmp)
      share!(Path.join(dir, host))
      share!(tmp)
      File.chmod!(Path.join(dir, host), 0o2750)
      File.chmod!(tmp, 0o2750)
      write_file!(Path.join(tmp, "privkey.pem"), key_pem, 0o640)
      write_file!(Path.join(tmp, "fullchain.pem"), chain_pem, 0o640)
      write_file!(Path.join(tmp, "meta.json"), Jason.encode!(meta), 0o640)
      File.rm_rf!(version_dir)
      # Rename is atomic: Envoy never sees a directory with only one file.
      File.rename!(tmp, version_dir)
      prune(Path.join(dir, host))
      {:ok, read(version_dir, host)}
    else
      _ -> {:error, "the ACME server returned an unreadable certificate"}
    end
  rescue
    e in File.Error -> {:error, Exception.message(e)}
  end

  defp write_file!(path, content, mode) do
    # Create with restrictive permissions before writing any secret byte.
    File.write!(path, "")
    share!(path)
    File.chmod!(path, mode)
    File.write!(path, content)
  end

  defp prune(host_dir) do
    host = Path.basename(host_dir)

    host_dir
    |> File.ls!()
    |> Enum.map(&{&1, read(Path.join(host_dir, &1), host)})
    |> Enum.sort_by(fn
      {_, nil} -> 0
      {_, c} -> -DateTime.to_unix(c.not_after)
    end)
    |> Enum.drop(@keep)
    |> Enum.each(fn {v, _} -> File.rm_rf(Path.join(host_dir, v)) end)
  end

  @doc "The ACME account key: loaded, or created and saved (0600)."
  def account_key(dir) do
    path = Path.join([dir, ".acme", "account.pem"])

    case File.read(path) do
      {:ok, pem} ->
        Envex.Acme.key_from_pem(pem)

      {:error, :enoent} ->
        jwk = Envex.Acme.generate_key()
        File.mkdir_p!(Path.dirname(path))
        File.chmod!(Path.dirname(path), 0o700)
        write_file!(path, Envex.Acme.key_to_pem(jwk), 0o600)
        jwk
    end
  end

  @doc "A new private key for a certificate, and its PEM."
  def new_key do
    key = X509.PrivateKey.new_ec(:secp256r1)
    {key, X509.PrivateKey.to_pem(key)}
  end

  @doc "A CSR (DER) for `hosts`; the first one is the subject."
  def csr(key, [first | _] = hosts) do
    key
    |> X509.CSR.new("/CN=#{first}",
      extension_request: [X509.Certificate.Extension.subject_alt_name(hosts)]
    )
    |> X509.CSR.to_der()
  end
end
