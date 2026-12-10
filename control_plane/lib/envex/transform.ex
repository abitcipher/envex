defmodule Envex.Transform do
  @moduledoc """
  Values of headers and query parameters that envex sets on a request or a
  response may use request variables:

      {client_ip}        the visitor's address
      {host}             the Host the visitor asked for
      {path}             the path (with the query string)
      {method}           GET, POST, ...
      {header:x-name}    a request header
      {query:name}       a query parameter

  Everything else is literal text. Envoy reads `%...%` in these values as
  its own commands, so a literal `%` is escaped (`%%`); without that, a value
  like `100%` made Envoy reject the whole configuration. Pure.
  """

  @vars %{
    "client_ip" => "%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT%",
    "host" => "%REQ(:AUTHORITY)%",
    "path" => "%REQ(:PATH)%",
    "method" => "%REQ(:METHOD)%"
  }
  @name ~r/^[A-Za-z0-9!#$&'*+.^_`|~-]{1,128}$/
  @query_name ~r/^[A-Za-z0-9._~-]{1,128}$/

  @doc "Names of the variables, for messages and the UI."
  def variables, do: ~w({client_ip} {host} {path} {method} {header:NAME} {query:NAME})

  @doc "Is this a valid value (known variables only)?"
  @spec check(String.t()) :: :ok | {:error, String.t()}
  def check(value), do: with({:ok, _} <- to_envoy(value), do: :ok)

  @doc "envex value → Envoy header value (variables → commands, `%` → `%%`)."
  @spec to_envoy(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def to_envoy(value) when is_binary(value) do
    ~r/\{([^{}]*)\}/
    |> Regex.split(value, include_captures: true)
    |> Enum.reduce_while({:ok, []}, fn part, {:ok, acc} ->
      case part do
        "{" <> rest ->
          case var(String.trim_trailing(rest, "}")) do
            {:ok, cmd} ->
              {:cont, {:ok, [cmd | acc]}}

            :error ->
              {:halt,
               {:error,
                "unknown variable {#{String.trim_trailing(rest, "}")}}; use #{Enum.join(variables(), ", ")}"}}
          end

        text ->
          {:cont, {:ok, [String.replace(text, "%", "%%") | acc]}}
      end
    end)
    |> case do
      {:ok, parts} -> {:ok, parts |> Enum.reverse() |> IO.iodata_to_binary()}
      error -> error
    end
  end

  defp var("header:" <> name),
    do: if(Regex.match?(@name, name), do: {:ok, "%REQ(#{name})%"}, else: :error)

  defp var("query:" <> name),
    do: if(Regex.match?(@query_name, name), do: {:ok, "%QUERY_PARAM(#{name})%"}, else: :error)

  defp var(name), do: Map.fetch(@vars, name)

  @doc "Envoy header value → envex value, for showing what was configured."
  @spec from_envoy(String.t()) :: String.t()
  def from_envoy(value) when is_binary(value) do
    reverse = Map.new(@vars, fn {k, v} -> {v, "{#{k}}"} end)

    ~r/%%|%[A-Z_]+(?:\([^)]*\))?%/
    |> Regex.replace(value, fn
      "%%" -> "%"
      "%REQ(" <> _ = cmd -> Map.get(reverse, cmd) || "{header:" <> inner(cmd) <> "}"
      "%QUERY_PARAM(" <> _ = cmd -> "{query:" <> inner(cmd) <> "}"
      cmd -> Map.get(reverse, cmd, cmd)
    end)
  end

  defp inner(cmd), do: cmd |> String.split(["(", ")"]) |> Enum.at(1)
end
