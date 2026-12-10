defmodule Envex.CertFixtures do
  @moduledoc "Self-signed certificates for tests."

  alias Envex.Certs.Cert

  @doc "A PEM chain and key PEM for `hosts`, valid `days` from `from`."
  def pem(hosts, opts \\ []) do
    key = X509.PrivateKey.new_ec(:secp256r1)
    from = Keyword.get(opts, :from, DateTime.utc_now() |> DateTime.add(-1, :day))
    days = Keyword.get(opts, :days, 90)

    cert =
      X509.Certificate.self_signed(key, "/CN=#{hd(hosts)}",
        template: :server,
        validity: X509.Certificate.Validity.new(from, DateTime.add(from, days, :day)),
        extensions: [subject_alt_name: X509.Certificate.Extension.subject_alt_name(hosts)]
      )

    {X509.Certificate.to_pem(cert), X509.PrivateKey.to_pem(key), cert}
  end

  @doc "A `%Cert{}` for `host` (paths are fake)."
  def cert(host, opts \\ []) do
    {_, _, cert} = pem([host], opts)
    Cert.from_x509(cert, host, "/certs/#{host}/1/fullchain.pem", "/certs/#{host}/1/privkey.pem")
  end
end
