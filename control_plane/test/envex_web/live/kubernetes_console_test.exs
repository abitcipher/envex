defmodule EnvexWeb.KubernetesConsoleTest do
  # Kubernetes routes on the console's pages (Phase 14.4).
  use EnvexWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Envex.Store
  alias Envex.Providers.Kubernetes.Mapper
  alias Envex.Connector.Status

  defp objects do
    %{
      ingresses: [
        %{
          "metadata" => %{"namespace" => "shop", "name" => "web"},
          "spec" => %{
            "ingressClassName" => "envex",
            "rules" => [
              %{
                "host" => "shop.k8s.test",
                "http" => %{
                  "paths" => [
                    %{
                      "path" => "/",
                      "pathType" => "Prefix",
                      "backend" => %{"service" => %{"name" => "web", "port" => %{"number" => 80}}}
                    }
                  ]
                }
              }
            ]
          }
        }
      ],
      services: [
        %{
          "metadata" => %{"namespace" => "shop", "name" => "web"},
          "spec" => %{"ports" => [%{"port" => 80}]}
        }
      ],
      slices: [
        %{
          "metadata" => %{
            "namespace" => "shop",
            "labels" => %{"kubernetes.io/service-name" => "web"}
          },
          "addressType" => "IPv4",
          "ports" => [%{"name" => "", "port" => 8080}],
          "endpoints" => [
            %{
              "addresses" => ["10.9.0.1"],
              "conditions" => %{"ready" => true},
              "targetRef" => %{"name" => "web-a"}
            }
          ]
        }
      ]
    }
  end

  setup do
    {ws, []} = Mapper.workloads(objects())
    Store.replace_all(:kubernetes, ws)
    on_exit(fn -> Store.forget(:kubernetes) end)
    :ok
  end

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("timed out")

      true ->
        Process.sleep(50)
        eventually(fun, tries - 1)
    end
  end

  test "a route from an Ingress is marked with it on the Routes page", %{conn: conn} do
    eventually(fn ->
      {:ok, view, _} = live(conn, ~p"/routes")
      has_element?(view, "[id^=k8s-route-]")
    end)

    {:ok, view, _} = live(conn, ~p"/routes")
    # Without the provider running: the Service it came from.
    assert view |> element("[id^=k8s-route-]") |> render() =~ "shop/web"

    assert view |> element("[id^=k8s-route-]") |> render() =~
             "From the Kubernetes Service shop/web"

    {:ok, _view, html} = live(conn, ~p"/")
    assert html =~ "1 Kubernetes pod"
  end

  test "the Connector shows it read-only, never importable" do
    eventually(fn -> Envex.Planner.current().snapshot.routes != [] end)

    [locked] = Status.locked(Envex.Planner.current().snapshot)
    assert locked.importable == false
    assert locked.source =~ "kubernetes"
    assert locked.hosts == ["shop.k8s.test"]
  end

  test "Settings shows the provider's state", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")
    assert has_element?(view, "#group-kubernetes")
    assert has_element?(view, "#setting-kubernetes")
    assert view |> element("#kubernetes-status") |> render() =~ "off"
  end
end
