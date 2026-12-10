defmodule Envex.Certs.Cert do
  @moduledoc "An issued certificate on disk (metadata only; never the key)."

  @enforce_keys [:host, :chain_path, :key_path, :not_before, :not_after]
  # `directory`: the ACME directory that issued it (nil if unknown).
  defstruct [
    :host,
    :chain_path,
    :key_path,
    :not_before,
    :not_after,
    :issuer,
    :serial,
    :directory,
    hosts: []
  ]

  @type t :: %__MODULE__{}

  def from_x509(cert, host, chain_path, key_path) do
    {:Validity, nb, na} = X509.Certificate.validity(cert)

    %__MODULE__{
      host: host,
      chain_path: chain_path,
      key_path: key_path,
      not_before: X509.DateTime.to_datetime(nb),
      not_after: X509.DateTime.to_datetime(na),
      serial: cert |> X509.Certificate.serial() |> Integer.to_string(16) |> String.downcase(),
      issuer:
        cert
        |> X509.Certificate.issuer()
        |> X509.RDNSequence.get_attr(:commonName)
        |> List.first(),
      hosts: san_hosts(cert)
    }
  end

  defp san_hosts(cert) do
    case X509.Certificate.extension(cert, :subject_alt_name) do
      {:Extension, _, _, names} -> for {:dNSName, n} <- names, do: to_string(n)
      _ -> []
    end
  end

  @doc "Valid now and covers `host`."
  def usable?(%__MODULE__{} = c, host, now \\ DateTime.utc_now()) do
    DateTime.compare(now, c.not_after) == :lt and host in c.hosts
  end

  @doc "Renew when less than a third of the lifetime is left (30 days for 90-day certificates)."
  def renew_due?(%__MODULE__{} = c, now \\ DateTime.utc_now()) do
    lifetime = DateTime.diff(c.not_after, c.not_before)
    DateTime.diff(c.not_after, now) < div(lifetime, 3)
  end
end
