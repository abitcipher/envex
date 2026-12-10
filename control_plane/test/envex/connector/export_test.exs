defmodule Envex.Connector.ExportTest do
  use ExUnit.Case, async: true

  alias Envex.Connector.Export

  defp n(id, type, data), do: %{"id" => id, "type" => type, "data" => data}
  defp e(s, t), do: %{"id" => "#{s}-#{t}", "source" => s, "target" => t}

  test "the export is a route file that parses back into the same routes" do
    doc = %{
      "nodes" => [
        n("d", "domain", %{"hosts" => "shop.example.com\nwww.shop.example.com", "tls" => true}),
        n("api", "path", %{"value" => "/api", "strip_prefix" => true}),
        n("au", "auth", %{"kind" => "basic", "users" => %{"me" => "$2y$05$abc\"def"}}),
        n("c1", "container", %{"container" => "api-1", "port" => 8080}),
        n("c2", "container", %{"container" => "api-2", "port" => 8080}),
        n("x", "external", %{"backend" => "https://status.vendor.io"}),
        n("d2", "domain", %{"hosts" => "status.example.com"}),
        n("broken", "domain", %{})
      ],
      "edges" => [e("d", "api"), e("api", "au"), e("au", "c1"), e("au", "c2"), e("d2", "x")]
    }

    yaml = Export.yaml(doc, version: 7, at: "2026-12-05")
    assert yaml =~ "# Exported from the envex Connector (version 7, 2026-12-05)."
    assert yaml =~ "# held back (broken): enter a domain"

    {routes, [], []} = Export.parse_back(yaml)
    api = Enum.find(routes, &(&1.name == "cx-d-api"))
    assert api.containers == ["api-1", "api-2"]
    assert api.options["port"] == "8080"
    assert api.options["basicauth.users.me"] == "$2y$05$abc\"def"
    assert api.options["path"] == "/api"
    assert api.options["host"] == "shop.example.com,www.shop.example.com"

    status = Enum.find(routes, &(&1.name == "cx-d2"))
    assert [%{host: "status.vendor.io", port: 443, tls: true}] = status.backends
  end

  test "an empty canvas exports an empty route file" do
    assert {[], [], []} = Export.parse_back(Export.yaml(%{"nodes" => [], "edges" => []}))
  end
end
