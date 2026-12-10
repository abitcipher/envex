defmodule Envex.Telemetry.SummaryTest do
  use ExUnit.Case, async: true

  alias Envex.Telemetry.Summary

  @bounds [1, 2, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10000]

  defp agg(requests, opts) do
    latency = List.duplicate(0, 14) |> List.replace_at(opts[:bucket] || 3, requests)

    %{
      requests: requests,
      classes: [0, 0, requests - (opts[:errors] || 0), 0, 0, opts[:errors] || 0],
      latency: latency,
      latency_sum_ms: requests * 8,
      bytes_received: 0,
      bytes_sent: 0
    }
  end

  test "rates, errors, series and grouping" do
    now = 1_000

    seconds = %{
      # 10 s ago and older: outside the rate window, inside the 60 s one.
      (now - 30) => %{{"web", "app"} => agg(50, errors: 5)},
      (now - 2) => %{{"web", "app"} => agg(10, []), {"api", "app"} => agg(4, errors: 4)},
      (now - 1) => %{{"web", "app"} => agg(6, []), {"", ""} => agg(2, [])},
      # the current second is still filling: not counted
      now => %{{"web", "app"} => agg(999, [])}
    }

    s = Summary.compute(seconds, @bounds, now)
    assert s.totals.requests == 72
    assert s.totals.errors == 9
    assert_in_delta s.totals.rps, 2.2, 0.001
    assert length(s.totals.series) == 60
    assert List.last(s.totals.series) == 8
    assert Enum.at(s.totals.series, 30) == 50

    assert s.routes["web"].requests == 66
    assert_in_delta s.routes["api"].error_rate, 1.0, 0.001
    assert s.services["app"].requests == 70
    refute Map.has_key?(s.routes, ""), "unmatched requests count in totals only"
    assert s.links[{"web", "app"}].requests == 66
  end

  test "percentiles interpolate inside the bucket" do
    # 100 requests, all in the 5..10 ms bucket (index 3)
    counts = List.duplicate(0, 14) |> List.replace_at(3, 100)
    assert Summary.percentile(counts, @bounds, 0.5) == 7.5
    assert Summary.percentile(counts, @bounds, 0.95) == 9.8
    assert Summary.percentile(List.duplicate(0, 14), @bounds, 0.5) == nil

    slow = List.duplicate(0, 14) |> List.replace_at(13, 3)
    assert Summary.percentile(slow, @bounds, 0.95) == 10_000.0
  end

  test "nothing yet" do
    s = Summary.compute(%{}, @bounds, 50)
    assert s.totals.requests == 0 and s.totals.rps == 0.0 and s.totals.p95_ms == nil
    assert s.routes == %{}
  end
end
