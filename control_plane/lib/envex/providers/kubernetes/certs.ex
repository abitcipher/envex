defmodule Envex.Providers.Kubernetes.Certs do
  @moduledoc """
  Certificates from the TLS Secrets Ingresses name (`spec.tls[].secretName`),
  written where Envoy reads certificates:

      <certs dir>/.k8s/<namespace>/<secret>/<serial>/fullchain.pem   0640
      <certs dir>/.k8s/<namespace>/<secret>/<serial>/privkey.pem     0640

  The same layout as ACME certificates (`Envex.Certs.Store`): a new
  `<serial>` directory per certificate, renamed into place, so Envoy never
  reads half a file; the two newest are kept. The leading dot keeps them out
  of the ACME store's own listing. Directories of Secrets no Ingress names
  any more are removed.
  """

  alias Envex.Certs.Cert
  alias Envex.Diagnostic

  @keep 2

  @doc """
  Writes what changed and returns `{%{host => Cert}, diagnostics}`.
  `secrets`: `%{{namespace, name} => secret object}`.
  """
  def sync(refs, secrets, dir) do
    {certs, diags} =
      Enum.reduce(refs, {%{}, []}, fn ref, {acc, ds} ->
        case materialize(ref, secrets[{ref.namespace, ref.secret}], dir) do
          {:ok, by_host, new_ds} -> {Map.merge(acc, by_host), ds ++ new_ds}
          {:error, d} -> {acc, ds ++ [d]}
        end
      end)

    prune_secrets(dir, refs)
    {certs, diags}
  end

  defp materialize(ref, nil, _dir) do
    {:error,
     Diagnostic.warning(
       :k8s_secret,
       "TLS secret #{ref.namespace}/#{ref.secret} not found (or not of type kubernetes.io/tls); " <>
         "#{Enum.join(ref.hosts, ", ")} wait for a certificate",
       workload: "ingress tls #{ref.namespace}/#{ref.secret}"
     )}
  end

  defp materialize(ref, secret, dir) do
    where = [workload: "secret #{ref.namespace}/#{ref.secret}"]

    with {:ok, chain} <- field(secret, "tls.crt"),
         {:ok, key} <- field(secret, "tls.key"),
         {:ok, cert} <-
           X509.Certificate.from_pem(chain) |> ok_or("tls.crt is not a PEM certificate"),
         :ok <- key_ok(key) do
      serial = cert |> X509.Certificate.serial() |> Integer.to_string(16) |> String.downcase()
      secret_dir = Path.join([dir, ref.namespace, ref.secret])
      version_dir = Path.join(secret_dir, serial)
      write_version(secret_dir, version_dir, chain, key)
      share_tree(secret_dir, version_dir)

      chain_path = Path.join(version_dir, "fullchain.pem")
      key_path = Path.join(version_dir, "privkey.pem")
      base = Cert.from_x509(cert, ref.secret, chain_path, key_path)

      {by_host, diags} =
        Enum.reduce(ref.hosts, {%{}, []}, fn host, {acc, ds} ->
          c = %{base | host: host, hosts: Enum.uniq([host | base.hosts])}

          cond do
            not covers?(base.hosts, host) ->
              {acc,
               ds ++
                 [
                   Diagnostic.warning(
                     :k8s_secret,
                     "the certificate doesn't cover #{host} (it is for #{Enum.join(base.hosts, ", ")})",
                     where
                   )
                 ]}

            not Cert.usable?(c, host) ->
              {acc, ds ++ [Diagnostic.warning(:k8s_secret, "the certificate has expired", where)]}

            true ->
              {Map.put(acc, host, c), ds}
          end
        end)

      {:ok, by_host, diags}
    else
      {:error, why} -> {:error, Diagnostic.error(:k8s_secret, why, where)}
    end
  rescue
    e in File.Error -> {:error, Diagnostic.error(:k8s_secret, Exception.message(e))}
  end

  @doc "Whether the certificate's names cover `host` (one wildcard level)."
  def covers?(names, host) do
    host in names or
      case String.split(host, ".", parts: 2) do
        [_, rest] -> ("*." <> rest) in names
        _ -> false
      end
  end

  defp field(secret, name) do
    with b64 when is_binary(b64) <- get_in(secret, ["data", name]),
         {:ok, v} <- Base.decode64(b64) do
      {:ok, v}
    else
      _ -> {:error, "the secret has no valid #{name}"}
    end
  end

  defp ok_or({:ok, v}, _), do: {:ok, v}
  defp ok_or(_, why), do: {:error, why}

  defp key_ok(pem) do
    case :public_key.pem_decode(pem) do
      [{type, _, :not_encrypted} | _]
      when type in [:RSAPrivateKey, :ECPrivateKey, :PrivateKeyInfo] ->
        :ok

      _ ->
        {:error, "tls.key is not an unencrypted PEM private key"}
    end
  end

  defp write_version(secret_dir, version_dir, chain, key) do
    unless File.exists?(Path.join(version_dir, "privkey.pem")) and
             File.read(Path.join(version_dir, "fullchain.pem")) == {:ok, chain} do
      tmp = version_dir <> ".tmp"
      File.rm_rf!(tmp)
      File.mkdir_p!(tmp)
      Envex.Certs.Store.share!(secret_dir)
      Envex.Certs.Store.share!(tmp)
      File.chmod!(secret_dir, 0o2750)
      File.chmod!(tmp, 0o2750)
      write_file!(Path.join(tmp, "privkey.pem"), key)
      write_file!(Path.join(tmp, "fullchain.pem"), chain)
      File.rm_rf!(version_dir)
      File.rename!(tmp, version_dir)
      prune_versions(secret_dir)
    end
  end

  # Envoy's group also on what an older envex wrote without it.
  defp share_tree(secret_dir, version_dir) do
    for p <- [secret_dir, version_dir | Path.wildcard(Path.join(version_dir, "*.pem"))],
        do: Envex.Certs.Store.share!(p)
  end

  defp write_file!(path, content) do
    File.write!(path, "")
    Envex.Certs.Store.share!(path)
    File.chmod!(path, 0o640)
    File.write!(path, content)
  end

  # Newest first by modification time; keep two.
  defp prune_versions(secret_dir) do
    secret_dir
    |> File.ls!()
    |> Enum.reject(&String.ends_with?(&1, ".tmp"))
    |> Enum.map(&{&1, File.stat!(Path.join(secret_dir, &1), time: :posix).mtime})
    |> Enum.sort_by(fn {_, t} -> -t end)
    |> Enum.drop(@keep)
    |> Enum.each(fn {v, _} -> File.rm_rf(Path.join(secret_dir, v)) end)
  end

  defp prune_secrets(dir, refs) do
    wanted = MapSet.new(refs, &{&1.namespace, &1.secret})

    with {:ok, namespaces} <- File.ls(dir) do
      for ns <- namespaces, {:ok, secrets} <- [File.ls(Path.join(dir, ns))], s <- secrets do
        unless MapSet.member?(wanted, {ns, s}), do: File.rm_rf(Path.join([dir, ns, s]))
      end
    end

    :ok
  end
end
