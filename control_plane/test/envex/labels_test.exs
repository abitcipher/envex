defmodule Envex.LabelsTest do
  use ExUnit.Case, async: true

  alias Envex.Labels
  alias Envex.Labels.Spec

  defp codes(diags), do: Enum.map(diags, & &1.code)

  test "not enabled → disabled" do
    assert Labels.parse(%{"edge.host" => "a.test"}) == {:disabled, []}
    assert Labels.parse(%{"edge.enable" => "false", "edge.host" => "a.test"}) == {:disabled, []}
  end

  test "simple form with defaults" do
    assert {:ok,
            [
              %Spec{
                name: "default",
                hosts: ["a.test", "b.test"],
                port: 4000,
                path: {:prefix, "/"}
              }
            ], []} =
             Labels.parse(%{
               "edge.enable" => "true",
               "edge.host" => "A.test, b.test",
               "edge.port" => "4000"
             })
  end

  test "all options" do
    labels = %{
      "edge.enable" => "yes",
      "edge.host" => "a.test",
      "edge.path" => "/api",
      "edge.strip_prefix" => "true",
      "edge.service" => "api",
      "edge.network" => "backend",
      "edge.protocol" => "grpc",
      "edge.timeout" => "2m",
      "edge.priority" => "-3",
      "edge.weight" => "5",
      "edge.healthcheck.path" => "/healthz"
    }

    assert {:ok, [spec], []} = Labels.parse(labels)

    assert %Spec{
             path: {:prefix, "/api"},
             strip_prefix: true,
             service: "api",
             network: "backend",
             protocol: :grpc,
             timeout_ms: 120_000,
             priority: -3,
             weight: 5,
             healthcheck_path: "/healthz"
           } = spec
  end

  test "named routes, sorted by name" do
    labels = %{
      "edge.enable" => "true",
      "edge.routes.web.host" => "app.test",
      "edge.routes.web.port" => "4000",
      "edge.routes.admin.host" => "admin.test",
      "edge.routes.admin.path.exact" => "/"
    }

    assert {:ok, [%Spec{name: "admin", path: {:exact, "/"}}, %Spec{name: "web", port: 4000}], []} =
             Labels.parse(labels)
  end

  test "an invalid route is reported, valid ones survive" do
    labels = %{
      "edge.enable" => "true",
      "edge.routes.ok.host" => "ok.test",
      "edge.routes.bad.host" => "bad host",
      "edge.routes.bad.port" => "99999"
    }

    assert {:ok, [%Spec{name: "ok"}], diags} = Labels.parse(labels)
    assert codes(diags) == [:invalid_label, :invalid_label]
    assert Enum.all?(diags, &(&1.route == "bad"))
  end

  test "tcp.* and udp.* labels aren't taken for typos" do
    assert {:ok, [_], diags} =
             Labels.parse(%{
               "edge.enable" => "true",
               "edge.host" => "a.test",
               "edge.tcp.pg.port" => "15432",
               "edge.udp.dns.port" => "15353",
               "edge.udp.dns.target_port" => "53",
               "edge.udp.dns.ipallow" => "10.0.0.0/8"
             })

    refute :unknown_label in codes(diags)

    # A container with only a UDP route: no typo warnings, no "no routes".
    assert {:ok, [], []} =
             Labels.parse(%{"edge.enable" => "true", "edge.udp.dns.port" => "15353"})
  end

  test "typos are warnings; tls is accepted" do
    assert {:ok, [_], diags} =
             Labels.parse(%{
               "edge.enable" => "true",
               "edge.host" => "a.test",
               "edge.prot" => "80",
               "edge.tls" => "true"
             })

    assert codes(diags) == [:unknown_label]
  end

  test "enabled without a host" do
    assert {:ok, [], [%{code: :no_routes}]} = Labels.parse(%{"edge.enable" => "true"})

    assert {:ok, [], [%{code: :missing_label}]} =
             Labels.parse(%{"edge.enable" => "true", "edge.port" => "80"})
  end

  test "custom prefix" do
    assert {:ok, [%Spec{hosts: ["a.test"]}], []} =
             Labels.parse(%{"x.enable" => "1", "x.host" => "a.test"}, "x.")
  end

  test "durations" do
    assert Labels.duration_ms("500ms") == {:ok, 500}
    assert Labels.duration_ms("15") == {:ok, 15}
    assert Labels.duration_ms("1h") == {:ok, 3_600_000}
    assert {:error, _} = Labels.duration_ms("0s")
    assert {:error, _} = Labels.duration_ms("soon")
  end

  test "a redirect by parts keeps what it doesn't set" do
    base = %{"edge.enable" => "true", "edge.host" => "a.test", "edge.path" => "/old"}

    {:ok, [spec], []} =
      Labels.parse(
        Map.merge(base, %{
          "edge.redirect.scheme" => "https",
          "edge.redirect.prefix" => "/new",
          "edge.redirect.port" => "443",
          "edge.redirect.code" => "301"
        })
      )

    assert spec.redirect == %{scheme: "https", host: "", port: 0, path: "", prefix: "/new"}
    assert spec.redirect_code == 301

    assert {:ok, [], [d]} =
             Labels.parse(
               Map.merge(base, %{
                 "edge.redirect" => "https://b.test",
                 "edge.redirect.host" => "c.test"
               })
             )

    assert d.message =~ "not both"

    assert {:ok, [], [d]} =
             Labels.parse(
               Map.merge(base, %{"edge.path.exact" => "/x", "edge.redirect.prefix" => "/new"})
             )

    assert d.message =~ "needs a prefix path"
  end
end
