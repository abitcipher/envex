defmodule Envex.Connector.StatusTest do
  use ExUnit.Case, async: true

  alias Envex.Connector.Status

  defp n(id, type, data), do: %{"id" => id, "type" => type, "data" => data}

  test "domain blocks carry DNS, reach and certificate per host" do
    doc = %{
      "nodes" => [
        n("d", "domain", %{"hosts" => "Shop.test\nwww.shop.test", "tls" => true}),
        n("h", "domain", %{"hosts" => "plain.test"})
      ],
      "edges" => []
    }

    domains = %{
      "shop.test" => %{
        dns: :ok,
        addresses: ["1.2.3.4"],
        public: ["1.2.3.4"],
        reach: :ok,
        reach_detail: nil
      },
      "plain.test" => %{
        dns: :elsewhere,
        addresses: ["9.9.9.9"],
        public: ["1.2.3.4"],
        reach: :skipped,
        reach_detail: nil
      }
    }

    certs = [%{host: "shop.test", phase: :failed, failure: %{reason: "rate limited"}, cert: nil}]
    s = Status.nodes(doc, [], [], "envex_edge", domains: domains, certs: certs)

    assert [shop, www] = s["d"].domain

    assert %{host: "shop.test", dns: :ok, reach: :ok, cert: "failed", cert_detail: "rate limited"} =
             shop

    assert %{host: "www.shop.test", checked: false, cert: "after_apply"} = www
    assert [%{dns: :elsewhere, cert: "off"}] = s["h"].domain
    assert Status.doc_hosts(doc) == ["shop.test", "www.shop.test", "plain.test"]
  end

  test "hosts as a list or as text" do
    assert Envex.Connector.Status.hosts(["A.test", "b.test"]) == ["a.test", "b.test"]
    assert Envex.Connector.Status.hosts("a.test\nb.test, a.test") == ["a.test", "b.test"]
  end
end
