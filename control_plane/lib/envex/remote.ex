defmodule Envex.Remote do
  @moduledoc """
  Remote servers: Envoys on other hosts, connected to xds_server over
  mutual TLS (the port `ENVEX_REMOTE_PORT`, at `ENVEX_REMOTE_HOST`).

  envex keeps its own small CA (in the data volume). Each server gets a
  client certificate for its name; xds_server accepts a connection only
  with a listed certificate, and only for that server's view. Re-issuing a
  server's certificate replaces the old one; revoking removes it, and its
  Envoy is disconnected at the next config update.

  `kit/1` writes everything a new server needs (Envoy bootstrap, compose
  file, certificates, installer) into a directory to copy there.
  """

  require Logger

  alias Envex.Control.V1alpha1, as: IR

  @name ~r/^[a-z0-9][a-z0-9-]{0,39}$/

  def dir, do: Path.join(System.get_env("ENVEX_DATA_DIR", "/var/lib/envex/data"), "remote")

  @doc "Where remote Envoys reach this server: `{host, port}`."
  def endpoint do
    host = env("ENVEX_REMOTE_HOST") || env("ENVEX_DOMAIN") || "localhost"
    port = String.to_integer(env("ENVEX_REMOTE_PORT") || "18443")
    {host, port}
  end

  @doc "Servers with a certificate: `[%{name, fingerprint, issued_at}]`."
  def servers do
    case File.read(path("servers.json")) do
      {:ok, json} -> Jason.decode!(json, keys: :atoms)
      _ -> []
    end
  end

  @doc """
  Issues a certificate for server `name` (replacing an earlier one) and
  returns `{:ok, %{cert_pem, key_pem, ca_pem}}`.
  """
  def issue(name) do
    with :ok <- check_name(name) do
      {ca, ca_key} = ca()
      key = X509.PrivateKey.new_ec(:secp256r1)

      cert =
        key
        |> X509.PublicKey.derive()
        |> X509.Certificate.new("/O=envex/CN=#{name}", ca, ca_key,
          template: :server,
          validity: 3650,
          extensions: [subject_alt_name: X509.Certificate.Extension.subject_alt_name([name])]
        )

      # Its WireGuard key (the private one goes only into its kit) and
      # tunnel address (kept when re-issued).
      {tunnel_private, tunnel_public} = Envex.Tunnel.keypair()

      entry = %{
        name: name,
        fingerprint: fingerprint(cert),
        issued_at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
        tunnel_ip: Envex.Tunnel.address_for(name, servers()),
        tunnel_key: tunnel_public
      }

      save_servers([entry | Enum.reject(servers(), &(&1.name == name))])
      Logger.info("remote: issued a certificate for server #{name}")
      Envex.Providers.Remote.refresh()
      Envex.Planner.recompile()

      {:ok,
       %{
         cert_pem: X509.Certificate.to_pem(cert),
         key_pem: X509.PrivateKey.to_pem(key, wrap: true),
         ca_pem: X509.Certificate.to_pem(ca),
         tunnel: Envex.Tunnel.kit_files(entry, tunnel_private)
       }}
    end
  end

  @doc "Removes a server's certificate: its Envoy is refused from now on."
  def revoke(name) do
    case Enum.split_with(servers(), &(&1.name == name)) do
      {[], _} ->
        {:error, :unknown_server}

      {_, rest} ->
        save_servers(rest)
        Logger.info("remote: revoked server #{name}")
        Envex.Providers.Remote.refresh()
        Envex.Planner.recompile()
        :ok
    end
  end

  @doc """
  The IR's remote access: nil (the port stays closed) until a server has a
  certificate.
  """
  def access do
    case servers() do
      [] ->
        nil

      list ->
        {ca, _} = ca()
        {cert, key} = server_cert(ca)

        %IR.RemoteAccess{
          ca_pem: X509.Certificate.to_pem(ca),
          server_cert_pem: cert,
          server_key_pem: key,
          servers:
            for(
              s <- Enum.sort_by(list, & &1.name),
              do: %IR.RemoteServer{name: s.name, cert_sha256: s.fingerprint}
            )
        }
    end
  rescue
    e ->
      Logger.error("remote: #{Exception.message(e)}; remote servers are off")
      nil
  end

  @doc """
  Writes a new server's kit to `out` (issuing its certificate): copy the
  directory to the server and run `install.sh` there.
  """
  def kit(name, out) do
    with {:ok, %{cert_pem: cert, key_pem: key, ca_pem: ca, tunnel: tunnel}} <- issue(name) do
      {host, port} = endpoint()

      fill =
        &(&1
          |> String.replace("__SERVER__", name)
          |> String.replace("__AGENT_IMAGE__", agent_image())
          |> String.replace("__TUNNEL_IMAGE__", tunnel_image())
          |> String.replace("__HOST__", host)
          |> String.replace("__PORT__", Integer.to_string(port)))

      File.mkdir_p!(Path.join(out, "tls"))
      File.chmod!(out, 0o700)

      for f <- ~w(envoy.yaml compose.yaml install.sh) do
        text = File.read!(Path.join(templates(), f))
        File.write!(Path.join(out, f), fill.(text))
      end

      File.chmod!(Path.join(out, "install.sh"), 0o755)
      write_private(Path.join(out, "tls/tls.key"), key)
      File.write!(Path.join(out, "tls/tls.crt"), cert)
      File.write!(Path.join(out, "tls/ca.crt"), ca)

      # The WireGuard sidecar: its image's sources, and (tunnel on) its config.
      File.mkdir_p!(Path.join(out, "tunnel-image"))

      for f <- ~w(Dockerfile tunnel.sh),
          do:
            File.cp!(
              Application.app_dir(:envex, "priv/tunnel/#{f}"),
              Path.join(out, "tunnel-image/#{f}")
            )

      File.mkdir_p!(Path.join(out, "tunnel"))
      for {f, text} <- tunnel, do: write_private(Path.join(out, "tunnel/#{f}"), text)
      {:ok, out}
    end
  end

  @doc """
  A new server's kit as a .tar.gz, kept for one download: `{:ok, token}`.
  Issuing replaces any earlier certificate of that server.
  """
  def kit_archive(name) do
    tmp = Path.join(System.tmp_dir!(), "envex-kit-#{System.unique_integer([:positive])}")
    out = Path.join(tmp, "envex-remote")

    try do
      with {:ok, _} <- kit(name, out) do
        token = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
        dir = Path.join(dir(), "downloads")
        File.mkdir_p!(dir)
        File.chmod!(dir, 0o700)
        prune(dir)
        archive = Path.join(dir, "#{token}.tar.gz")

        files =
          for f <- Path.wildcard(Path.join(out, "**"), match_dot: true), File.regular?(f), do: f

        :ok =
          :erl_tar.create(
            String.to_charlist(archive),
            for(
              f <- files,
              do: {String.to_charlist(Path.relative_to(f, tmp)), String.to_charlist(f)}
            ),
            [:compressed]
          )

        File.chmod!(archive, 0o600)
        {:ok, token}
      end
    after
      File.rm_rf(tmp)
    end
  end

  @doc "The kit archive for a token, removed once read: `{:ok, binary}` or `:error`."
  def take_archive(token) when is_binary(token) do
    file = Path.join([dir(), "downloads", "#{token}.tar.gz"])

    with true <- Regex.match?(~r/^[A-Za-z0-9_-]{32}$/, token),
         {:ok, data} <- File.read(file) do
      File.rm(file)
      {:ok, data}
    else
      _ -> :error
    end
  end

  # Kits not downloaded within 15 minutes are deleted (they hold a key).
  defp prune(dir) do
    cutoff = System.os_time(:second) - 15 * 60

    for f <- Path.wildcard(Path.join(dir, "*.tar.gz")),
        {:ok, %{mtime: m}} <- [File.stat(f, time: :posix)],
        m < cutoff,
        do: File.rm(f)
  end

  @doc """
  Remote servers' Envoys don't have the certificate files: when any remote
  server exists, each certificate also carries its contents (xds_server
  puts them only into remote servers' views). A file that can't be read
  leaves that certificate to local Envoys.
  """
  def with_certificate_contents(%IR.Snapshot{remote: nil} = s), do: s

  def with_certificate_contents(%IR.Snapshot{certificates: certs} = s) do
    %{s | certificates: Enum.map(certs, &with_pem/1)}
  end

  defp with_pem(%IR.Certificate{source: {:files, f}} = c) do
    with {:ok, chain} <- File.read(f.cert_chain_path),
         {:ok, key} <- File.read(f.private_key_path) do
      %{c | pem: %IR.CertificatePem{cert_chain: chain, private_key: key}}
    else
      _ -> c
    end
  end

  defp with_pem(c), do: c

  # ── internals ─────────────────────────────────────────────────────────────

  defp env(key) do
    case System.get_env(key) do
      v when v in [nil, ""] -> nil
      v -> String.trim(v)
    end
  end

  defp templates, do: Application.app_dir(:envex, "priv/remote")

  @doc """
  The images a remote server's kit runs: the same versions as this server
  (`ENVEX_AGENT_IMAGE`, `ENVEX_TUNNEL_IMAGE`, set by envex's compose file).
  """
  def agent_image, do: System.get_env("ENVEX_AGENT_IMAGE") || "envex/xds_server:dev"
  def tunnel_image, do: System.get_env("ENVEX_TUNNEL_IMAGE") || "envex/tunnel:dev"

  @doc "Whether the kit's agent image is a local build (no registry host)."
  def local_agent_image?, do: length(String.split(agent_image(), "/")) < 3

  defp check_name(name) do
    if is_binary(name) and Regex.match?(@name, name) and name != "main",
      do: :ok,
      else: {:error, "server names are lowercase letters, digits and - (not \"main\")"}
  end

  defp fingerprint(cert),
    do: :crypto.hash(:sha256, X509.Certificate.to_der(cert)) |> Base.encode16(case: :lower)

  defp path(file), do: Path.join(dir(), file)

  defp save_servers(list) do
    File.mkdir_p!(dir())

    write_private(
      path("servers.json"),
      Jason.encode!(Enum.sort_by(list, & &1.name), pretty: true)
    )

    Envex.Tunnel.sync(list)
  end

  # The CA, created on first use (10 years).
  defp ca do
    case {File.read(path("ca.pem")), File.read(path("ca.key"))} do
      {{:ok, pem}, {:ok, key}} ->
        {X509.Certificate.from_pem!(pem), X509.PrivateKey.from_pem!(key)}

      _ ->
        File.mkdir_p!(dir())
        File.chmod!(dir(), 0o700)
        key = X509.PrivateKey.new_ec(:secp256r1)

        ca =
          X509.Certificate.self_signed(key, "/O=envex/CN=envex remote servers CA",
            template: :root_ca,
            validity: 3650
          )

        write_private(path("ca.key"), X509.PrivateKey.to_pem(key, wrap: true))
        File.write!(path("ca.pem"), X509.Certificate.to_pem(ca))
        Logger.info("remote: created the CA for remote servers")
        {ca, key}
    end
  end

  # xds_server's certificate for the remote port, for ENVEX_REMOTE_HOST;
  # re-issued when the host changes.
  defp server_cert(ca) do
    {host, _} = endpoint()

    with {:ok, pem} <- File.read(path("server.pem")),
         {:ok, key} <- File.read(path("server.key")),
         {:ok, cert} <- X509.Certificate.from_pem(pem),
         true <- host in sans(cert) do
      {pem, key}
    else
      _ ->
        {_, ca_key} = ca()
        key = X509.PrivateKey.new_ec(:secp256r1)

        cert =
          key
          |> X509.PublicKey.derive()
          |> X509.Certificate.new("/O=envex/CN=#{host}", ca, ca_key,
            template: :server,
            validity: 3650,
            extensions: [subject_alt_name: X509.Certificate.Extension.subject_alt_name([host])]
          )

        write_private(path("server.key"), X509.PrivateKey.to_pem(key, wrap: true))
        File.write!(path("server.pem"), X509.Certificate.to_pem(cert))
        {X509.Certificate.to_pem(cert), X509.PrivateKey.to_pem(key, wrap: true)}
    end
  end

  defp sans(cert) do
    case X509.Certificate.extension(cert, :subject_alt_name) do
      {:Extension, _, _, names} -> for {:dNSName, n} <- names, do: to_string(n)
      _ -> []
    end
  end

  defp write_private(file, data) do
    File.write!(file, "")
    File.chmod!(file, 0o600)
    File.write!(file, data)
  end
end
