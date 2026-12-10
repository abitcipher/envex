defmodule Envex.RouteMatcherTest do
  use ExUnit.Case, async: true

  import Envex.IRFixtures
  alias Envex.RouteMatcher
  alias Envex.Control.V1alpha1, as: IR

  defp name({:route, r, _}), do: r.name
  defp name(other), do: other

  test "exact beats prefix, longer prefix beats /" do
    s = demo()

    assert name(RouteMatcher.match(s, "app.test", "/healthz")) ==
             "web" |> then(fn _ -> "health" end)

    assert name(RouteMatcher.match(s, "app.test", "/api/users")) == "api"
    assert name(RouteMatcher.match(s, "app.test", "/about")) == "web"
  end

  test "header, query and method matches" do
    canary = %{
      route("canary", ["app.test"], "/", "web")
      | headers: [%IR.ValueMatch{name: "x-env", value: "canary"}],
        query: [%IR.ValueMatch{name: "v", value: "[0-9]+", regex: true}]
    }

    post = %{route("post", ["app.test"], "/", "api") | method: "POST"}
    s = %{demo() | routes: demo().routes ++ [canary, post]}

    assert name(RouteMatcher.match(s, "app.test", "/x")) == "web"
    assert name(RouteMatcher.match(s, "app.test", "/x", method: "post")) == "post"

    assert name(RouteMatcher.match(s, "app.test", "/x?v=2", headers: %{"X-Env" => "canary"})) ==
             "canary"

    assert name(RouteMatcher.match(s, "app.test", "/x?v=a", headers: %{"x-env" => "canary"})) ==
             "web"

    assert name(RouteMatcher.match(s, "app.test", "/x?v=2")) == "web"
  end

  test "prefixes match on segments" do
    assert name(RouteMatcher.match(demo(), "app.test", "/apix")) == "web"
    assert name(RouteMatcher.match(demo(), "app.test", "/api")) == "api"
  end

  test "host matching ignores port and case; wildcards match subdomains" do
    assert name(RouteMatcher.match(demo(), "APP.test:8080", "/api/x")) == "api"
    assert name(RouteMatcher.match(demo(), "eu.app.test", "/api/x")) == "web"
  end

  test "strip_prefix rewrites the upstream path" do
    assert {:route, _, %{rewritten_path: "/users"}} =
             RouteMatcher.match(demo(), "app.test", "/api/users")

    assert {:route, _, %{rewritten_path: "/"}} = RouteMatcher.match(demo(), "app.test", "/api")

    assert {:route, _, %{rewritten_path: "/about"}} =
             RouteMatcher.match(demo(), "app.test", "/about?x=1")
  end

  test "unknown host is not found" do
    assert {:not_found, why} = RouteMatcher.match(demo(), "other.test", "/")
    assert why =~ "no virtual host"
  end
end
