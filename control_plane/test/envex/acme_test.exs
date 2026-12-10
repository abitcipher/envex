defmodule Envex.AcmeTest do
  use ExUnit.Case, async: true

  alias Envex.Acme

  @dir %{"newNonce" => "http://acme.test/nonce", "newAccount" => "http://acme.test/acct"}

  defp stub(fun), do: Req.Test.stub(__MODULE__, fun)
  defp opts(extra \\ []), do: [req_options: [plug: {Req.Test, __MODULE__}]] ++ extra

  test "an empty CA file means the system CAs (compose passes unset vars as \"\")" do
    stub(&Req.Test.json(&1, @dir))

    assert {:ok, %Acme{directory: @dir}} =
             Acme.new("http://acme.test/dir", Acme.generate_key(), opts(cacertfile: ""))
  end

  test "registration sends a signed JWS with the public key and keeps the account URL" do
    stub(fn conn ->
      case conn.request_path do
        "/dir" ->
          Req.Test.json(conn, @dir)

        "/nonce" ->
          conn |> Plug.Conn.put_resp_header("replay-nonce", "n1") |> Plug.Conn.send_resp(200, "")

        "/acct" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          %{"protected" => p, "payload" => payload} = Jason.decode!(body)
          header = p |> Base.url_decode64!(padding: false) |> Jason.decode!()
          send(self(), {:header, header, Base.url_decode64!(payload, padding: false)})

          conn
          |> Plug.Conn.put_resp_header("location", "http://acme.test/acct/7")
          |> Plug.Conn.send_resp(201, "{}")
      end
    end)

    {:ok, acme} = Acme.new("http://acme.test/dir", Acme.generate_key(), opts())
    assert {:ok, %{kid: "http://acme.test/acct/7"}} = Acme.register(acme, "ops@example.test")

    assert_received {:header,
                     %{
                       "alg" => "ES256",
                       "nonce" => "n1",
                       "url" => "http://acme.test/acct",
                       "jwk" => %{"kty" => "EC"}
                     }, payload}

    assert %{"termsOfServiceAgreed" => true, "contact" => ["mailto:ops@example.test"]} =
             Jason.decode!(payload)
  end

  test "problem documents become short readable errors" do
    assert Acme.problem(%{
             "type" => "urn:ietf:params:acme:error:rateLimited",
             "detail" => "too many certificates"
           }) == "rateLimited: too many certificates"
  end
end
