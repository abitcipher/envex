defmodule Envex.Telemetry.Summary do
  @moduledoc """
  Pure traffic maths: per-second buckets in, console figures out.

  A bucket is `%{{route, service} => agg}` for one second, where `agg` is
  `%{requests, classes, latency, latency_sum_ms, bytes_received, bytes_sent}`
  (`classes`: counts for [no response, 1xx, 2xx, 3xx, 4xx, 5xx]; `latency`:
  counts per latency bucket, see `bounds`).
  """

  @type agg :: %{
          requests: non_neg_integer(),
          classes: [non_neg_integer()],
          latency: [non_neg_integer()],
          latency_sum_ms: non_neg_integer(),
          bytes_received: non_neg_integer(),
          bytes_sent: non_neg_integer()
        }

  @type figures :: %{
          rps: float(),
          requests: non_neg_integer(),
          errors: non_neg_integer(),
          error_rate: float(),
          p50_ms: number() | nil,
          p95_ms: number() | nil,
          series: [non_neg_integer()]
        }

  @doc "Aggregate for one route/service from one `RouteTraffic`."
  def agg_of(rt) do
    %{
      requests: rt.requests,
      classes: pad(rt.status_classes, 6),
      latency: rt.latency_buckets,
      latency_sum_ms: rt.latency_sum_ms,
      bytes_received: rt.bytes_received,
      bytes_sent: rt.bytes_sent
    }
  end

  def empty_agg(buckets) do
    %{
      requests: 0,
      classes: List.duplicate(0, 6),
      latency: List.duplicate(0, buckets),
      latency_sum_ms: 0,
      bytes_received: 0,
      bytes_sent: 0
    }
  end

  def merge(nil, b), do: b
  def merge(a, nil), do: a

  def merge(a, b) do
    %{
      requests: a.requests + b.requests,
      classes: add(a.classes, b.classes),
      latency: add(a.latency, b.latency),
      latency_sum_ms: a.latency_sum_ms + b.latency_sum_ms,
      bytes_received: a.bytes_received + b.bytes_received,
      bytes_sent: a.bytes_sent + b.bytes_sent
    }
  end

  @doc """
  Figures for the last `window` seconds before `now_s` (exclusive: the
  current second is still filling). `rate_window` seconds feed `rps`.

  Returns `%{totals: figures, routes: %{route => figures},
  services: %{service => figures}, links: %{{route, service} => figures}}`.
  """
  def compute(seconds, bounds, now_s, window \\ 60, rate_window \\ 10) do
    range = (now_s - window)..(now_s - 1)//1
    buckets = length(bounds) + 1

    # One pass: per key, a per-second series and the merged aggregate.
    keyed =
      for s <- range, {key, agg} <- Map.get(seconds, s, %{}), reduce: %{} do
        acc ->
          Map.update(acc, key, %{series: %{s => agg.requests}, agg: agg}, fn e ->
            %{
              series: Map.update(e.series, s, agg.requests, &(&1 + agg.requests)),
              agg: merge(e.agg, agg)
            }
          end)
      end

    figures = fn entries ->
      agg = Enum.reduce(entries, empty_agg(buckets), &merge(&2, &1.agg))
      series = for s <- range, do: Enum.sum(Enum.map(entries, &Map.get(&1.series, s, 0)))
      figures(agg, series, bounds, rate_window)
    end

    group = fn key_fun ->
      keyed
      |> Enum.group_by(fn {k, _} -> key_fun.(k) end, fn {_, e} -> e end)
      |> Map.new(fn {k, entries} -> {k, figures.(entries)} end)
    end

    %{
      totals: figures.(Map.values(keyed)),
      routes: group.(fn {route, _} -> route end) |> Map.delete(""),
      services: group.(fn {_, service} -> service end) |> Map.delete(""),
      links: group.(& &1)
    }
  end

  defp figures(agg, series, bounds, rate_window) do
    errors = Enum.at(agg.classes, 5, 0)
    recent = series |> Enum.take(-rate_window) |> Enum.sum()

    %{
      rps: recent / rate_window,
      requests: agg.requests,
      errors: errors,
      error_rate: if(agg.requests > 0, do: errors / agg.requests, else: 0.0),
      p50_ms: percentile(agg.latency, bounds, 0.50),
      p95_ms: percentile(agg.latency, bounds, 0.95),
      series: series
    }
  end

  @doc """
  Estimated percentile from histogram counts: linear within the bucket that
  holds the rank. Past the last bound the answer is that bound (shown as
  "≥"). `nil` without data.
  """
  def percentile(counts, bounds, q) do
    total = Enum.sum(counts)

    if total == 0 do
      nil
    else
      rank = q * total
      lowers = [0 | bounds]
      uppers = bounds ++ [List.last(bounds)]

      counts
      |> Enum.zip(Enum.zip(lowers, uppers))
      |> Enum.reduce_while(0, fn {count, {lo, hi}}, seen ->
        if count > 0 and seen + count >= rank do
          {:halt, {:found, lo + (hi - lo) * max(rank - seen, 0) / count}}
        else
          {:cont, seen + count}
        end
      end)
      |> case do
        {:found, v} -> Float.round(v * 1.0, 1)
        _ -> List.last(bounds) * 1.0
      end
    end
  end

  defp add(a, b) when length(a) == length(b), do: Enum.zip_with(a, b, &(&1 + &2))
  defp add(a, b), do: add(pad(a, max(length(a), length(b))), pad(b, max(length(a), length(b))))

  defp pad(list, n), do: list ++ List.duplicate(0, max(n - length(list), 0))
end
