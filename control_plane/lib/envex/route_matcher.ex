defmodule Envex.RouteMatcher do
  @moduledoc """
  Pure: which route would Envoy pick for `host` + `path`, given a snapshot?

  Mirrors xds_server's translation (one virtual host per domain) and
  Envoy's matching:
  * virtual host: exact domain > longest `*.suffix` wildcard > `*`
  * route: exact > regex > longest prefix, then a method match, more
    header matches, more query matches, then priority > order. Prefixes
    other than `/` match on path segments (`/api` matches `/api/x` but not
    `/apix`).

  `request` may give the `method` (default GET) and `headers` (a map,
  names in any case); query parameters come from the path.
  """

  alias Envex.Control.V1alpha1, as: IR

  @type result ::
          {:route, IR.Route.t(), %{vhost: String.t(), rewritten_path: String.t()}}
          | {:not_found, String.t()}

  @spec match(IR.Snapshot.t(), String.t(), String.t(), keyword()) :: result()
  def match(%IR.Snapshot{routes: routes}, host, path, request \\ []) do
    host = host |> String.downcase() |> String.split(":") |> hd()
    {path, query} = split_query(path)

    req = %{
      method: request |> Keyword.get(:method, "GET") |> String.upcase(),
      headers:
        Map.new(Keyword.get(request, :headers, %{}), fn {k, v} -> {String.downcase(k), v} end),
      query: query
    }

    domains = routes |> Enum.flat_map(& &1.hosts) |> Enum.uniq()

    case pick_domain(domains, host) do
      nil ->
        {:not_found, "no virtual host for #{host}; Envoy answers with the envex 404"}

      domain ->
        candidates =
          routes
          |> Enum.with_index()
          |> Enum.filter(fn {r, _} -> domain in r.hosts end)
          |> Enum.sort_by(fn {r, i} -> specificity(r, i) end)

        case Enum.find(candidates, fn {r, _} ->
               path_matches?(r, path) and request_matches?(r, req)
             end) do
          {route, _} -> {:route, route, %{vhost: domain, rewritten_path: rewrite(route, path)}}
          nil -> {:not_found, "virtual host #{domain} has no route for #{path}"}
        end
    end
  end

  defp pick_domain(domains, host) do
    cond do
      host in domains ->
        host

      wildcard =
          domains
          |> Enum.filter(&wildcard_match?(&1, host))
          |> Enum.max_by(&String.length/1, fn -> nil end) ->
        wildcard

      "*" in domains ->
        "*"

      true ->
        nil
    end
  end

  defp wildcard_match?("*." <> suffix, host), do: String.ends_with?(host, "." <> suffix)
  defp wildcard_match?(_, _), do: false

  defp kind(%IR.Route{path: %IR.PathMatch{kind: kind}}) when kind != nil, do: kind
  defp kind(_), do: {:prefix, "/"}

  defp specificity(r, i) do
    {rank, len} =
      case kind(r) do
        {:exact, p} -> {0, String.length(p)}
        {:regex, _} -> {1, 0}
        {:prefix, p} -> {2, String.length(String.trim_trailing(p, "/"))}
      end

    {rank, -len, r.method in [nil, ""], -length(r.headers), -length(r.query), -r.priority, i}
  end

  defp split_query(""), do: {"/", %{}}

  defp split_query(path) do
    case String.split(path, "?", parts: 2) do
      [p, q] -> {p, q |> URI.query_decoder() |> Enum.reverse() |> Map.new()}
      [p] -> {p, %{}}
    end
  end

  defp request_matches?(r, req) do
    r.method in [nil, "", req.method] and
      Enum.all?(r.headers, &value_matches?(&1, req.headers[&1.name])) and
      Enum.all?(r.query, &value_matches?(&1, req.query[&1.name]))
  end

  defp value_matches?(_m, nil), do: false
  defp value_matches?(%{regex: true, value: re}, v), do: match_regex?(re, v)
  defp value_matches?(%{value: want}, v), do: v == want

  defp path_matches?(r, path) do
    case kind(r) do
      {:exact, p} -> path == p
      {:regex, re} -> match_regex?(re, path)
      {:prefix, p} -> prefix_match?(String.trim_trailing(p, "/"), path)
    end
  end

  defp prefix_match?("", _path), do: true
  defp prefix_match?(p, path), do: path == p or String.starts_with?(path, p <> "/")

  # Envoy uses RE2 with full-match semantics; PCRE is close enough for a preview.
  defp match_regex?(re, path) do
    case Regex.compile("\\A(?:" <> re <> ")\\z") do
      {:ok, regex} -> Regex.match?(regex, path)
      {:error, _} -> false
    end
  end

  defp rewrite(%IR.Route{strip_prefix: true} = r, path) do
    case kind(r) do
      {:prefix, p} ->
        p = String.trim_trailing(p, "/")
        "/" <> (path |> String.replace_prefix(p, "") |> String.trim_leading("/"))

      _ ->
        path
    end
  end

  defp rewrite(_, path), do: path
end
