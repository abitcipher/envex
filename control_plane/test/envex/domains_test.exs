defmodule Envex.DomainsTest do
  use ExUnit.Case, async: false

  alias Envex.Domains

  setup do
    prev = Application.get_env(:envex, Domains)
    on_exit(fn -> Application.put_env(:envex, Domains, prev || []) end)
    :ok
  end

  test "classify" do
    assert Domains.classify(["1.2.3.4"], []) == :unknown
    assert Domains.classify([], ["1.2.3.4"]) == :missing
    assert Domains.classify(["5.6.7.8", "1.2.3.4"], ["1.2.3.4"]) == :ok
    assert Domains.classify(["5.6.7.8"], ["1.2.3.4"]) == :elsewhere
  end

  test "precheck: nothing assumed without this server's addresses; otherwise DNS must point here" do
    Application.put_env(:envex, Domains, public_ips: [])
    assert Domains.precheck("localhost") == :ok

    Application.put_env(:envex, Domains, public_ips: ["127.0.0.1"])
    assert Domains.precheck("localhost") == :ok

    Application.put_env(:envex, Domains, public_ips: ["203.0.113.9"])
    assert {:error, msg} = Domains.precheck("localhost")
    assert msg =~ "not this server (203.0.113.9)"

    assert {:error, msg} = Domains.precheck("no-such-host.invalid")
    assert msg =~ "no DNS record yet; point an A record at 203.0.113.9"
  end

  test "public addresses are inferred from the console's host name, never loopback" do
    Application.put_env(:envex, Domains, public_ips: [], infer_from: "localhost")
    assert Domains.public_ips() == []
  end

  test "reach: the probe answer must come back through the domain" do
    Application.put_env(:envex, Domains, public_ips: ["127.0.0.1"])

    # The real answer is published through Envex.Certs; a stand-in fetch
    # echoes whatever envex serves for that token.
    echo = fn url, _host ->
      token = url |> String.split("/") |> List.last()
      %{challenges: cs} = Envex.Certs.compile_inputs()

      case Enum.find(cs, &(&1.token == token)) do
        %{key_authorization: a} -> {:ok, a}
        nil -> {:error, "HTTP 404 instead of the check answer"}
      end
    end

    r = Domains.run("localhost", echo)
    assert %{dns: :ok, reach: :ok, addresses: addrs} = r
    assert "127.0.0.1" in addrs
    assert Envex.Certs.compile_inputs().challenges == [], "the probe is withdrawn afterwards"

    r = Domains.run("localhost", fn _, _ -> {:ok, "something else"} end)
    assert %{reach: :failed, reach_detail: "another server answered" <> _} = r

    Application.put_env(:envex, Domains, public_ips: ["203.0.113.9"])
    assert %{dns: :elsewhere, reach: :skipped} = Domains.run("localhost", echo)
  end
end
