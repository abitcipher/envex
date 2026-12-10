defmodule Envex.PolicyTest do
  use ExUnit.Case, async: true

  alias Envex.Policy

  test "parses every option" do
    assert {:ok, p} =
             Policy.parse(%{
               "ipallow" => "203.0.113.7, 10.0.0.0/8 ,2001:db8::/32",
               "cors.origins" => "https://app.example.com",
               "cors.methods" => "get,post",
               "cors.credentials" => "true",
               "cors.maxage" => "10m",
               "ratelimit" => "100/s",
               "ratelimit.burst" => "300",
               "compress" => "yes",
               "retries" => "2",
               "timeout" => "30s",
               "headers.request.set.X-Env" => "prod",
               "headers.response.set.Strict-Transport-Security" => "max-age=63072000",
               "headers.response.remove" => "Server, X-Powered-By"
             })

    assert p.ip_allow == ["203.0.113.7/32", "10.0.0.0/8", "2001:db8::/32"]
    assert p.cors.origins == ["https://app.example.com"] and p.cors.methods == ["GET", "POST"]
    assert p.cors.credentials and p.cors.max_age_s == 600
    assert p.rate_limit == %{requests: 100, per_s: 1, burst: 300}
    assert p.compress == true and p.retries == 2 and p.timeout_ms == 30_000
    assert p.request_set == %{"x-env" => "prod"}
    assert p.response_set == %{"strict-transport-security" => "max-age=63072000"}
    assert p.response_remove == ["server", "x-powered-by"]
  end

  test "reports every problem" do
    assert {:error, errors} =
             Policy.parse(%{
               "ipallow" => "300.1.1.1",
               "ratelimit" => "fast",
               "cors.origins" => "app.example.com",
               "headers.request.set.Host" => "x",
               "retries" => "99"
             })

    assert length(errors) == 5
    assert Enum.any?(errors, &(&1 =~ "managed by Envoy"))
  end

  test "cross checks" do
    assert {:error, [msg]} = Policy.parse(%{"cors.methods" => "GET"})
    assert msg =~ "needs cors.origins"

    assert {:error, [msg]} = Policy.parse(%{"cors.origins" => "*", "cors.credentials" => "true"})
    assert msg =~ "can't be combined"

    assert {:error, [msg]} = Policy.parse(%{"ratelimit" => "10/s", "ratelimit.burst" => "5"})
    assert msg =~ "at least the rate"
  end

  test "merge: later wins, headers combine, unset fields don't override" do
    {:ok, a} =
      Policy.parse(%{"ratelimit" => "10/s", "compress" => "true", "headers.request.set.a" => "1"})

    {:ok, b} =
      Policy.parse(%{
        "ipallow" => "10.0.0.0/8",
        "headers.request.set.a" => "2",
        "headers.request.set.b" => "3"
      })

    {:ok, c} = Policy.parse(%{"compress" => "false"})

    m = Policy.merge_all([a, b, c])
    assert m.rate_limit.requests == 10
    assert m.ip_allow == ["10.0.0.0/8"]
    assert m.compress == false
    assert m.request_set == %{"a" => "2", "b" => "3"}
    assert Policy.summary(m) == ["IP allow-list (1)", "rate limit 10/s", "request headers (2)"]
  end

  test "option keys" do
    assert Policy.option_key?("ratelimit")
    assert Policy.option_key?("headers.response.set.X-Frame-Options")
    refute Policy.option_key?("headers.response.set.")
    refute Policy.option_key?("host")
  end

  test "headers.*.add adds a value next to the request's own" do
    {:ok, p} =
      Policy.parse(%{"headers.request.add.X-Tag" => "a", "headers.response.add.vary" => "accept"})

    assert p.request_add == %{"x-tag" => "a"}
    assert p.response_add == %{"vary" => "accept"}
    assert "request headers (1)" in Policy.summary(p)
    assert {"Request headers", "add x-tag: a"} in Policy.details(p)
  end
end
