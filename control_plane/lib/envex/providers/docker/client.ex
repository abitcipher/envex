defmodule Envex.Providers.Docker.Client do
  @moduledoc """
  Minimal Docker Engine API client (Req), for a unix socket or a TCP endpoint
  such as docker-socket-proxy. Reads go to the read-only proxy; the write
  calls (`connect_network/3`, `container_action/3`) to the write proxy
  (`Envex.DockerActions`).
  """

  @doc "`unix:///var/run/docker.sock`, `tcp://socket-proxy:2375` or `http://…`."
  @spec new(String.t(), keyword()) :: Req.Request.t()
  def new(docker_host, opts \\ []) do
    base =
      case URI.parse(docker_host) do
        %URI{scheme: "unix", path: path} ->
          Req.new(base_url: "http://docker", unix_socket: path)

        %URI{scheme: "tcp", host: host, port: port} ->
          Req.new(base_url: "http://#{host}:#{port || 2375}")

        %URI{scheme: scheme} when scheme in ["http", "https"] ->
          Req.new(base_url: docker_host)
      end

    Req.merge(
      base,
      Keyword.merge(
        [retry: false, receive_timeout: 10_000, connect_options: [timeout: 5_000]],
        opts
      )
    )
  end

  @doc "Ids of running containers, all of them or those that carry `label` (any value)."
  def list_ids(req, label \\ nil) do
    params = if label, do: [filters: Jason.encode!(%{label: [label]})], else: []

    case Req.get(req, url: "/containers/json", params: params) do
      {:ok, %{status: 200, body: list}} -> {:ok, Enum.map(list, & &1["Id"])}
      {:ok, %{status: status, body: body}} -> {:error, {:http, status, body}}
      {:error, e} -> {:error, e}
    end
  end

  def inspect_container(req, id) do
    case Req.get(req, url: "/containers/#{id}/json") do
      {:ok, %{status: 200, body: body}} -> {:ok, body}
      {:ok, %{status: 404}} -> {:error, :not_found}
      {:ok, %{status: status, body: body}} -> {:error, {:http, status, body}}
      {:error, e} -> {:error, e}
    end
  end

  @doc """
  Opens the event stream; chunks arrive in the caller's mailbox (see
  `Req.parse_message/2`). Container and network events only.
  """
  def stream_events(req) do
    filters = Jason.encode!(%{type: ["container", "network"]})

    case Req.get(req,
           url: "/events",
           params: [filters: filters],
           into: :self,
           receive_timeout: :infinity
         ) do
      {:ok, %{status: 200} = resp} -> {:ok, resp}
      {:ok, %{status: status}} -> {:error, {:http, status}}
      {:error, e} -> {:error, e}
    end
  end

  @doc "Attaches a container to a network (`POST /networks/{net}/connect`)."
  def connect_network(req, network, container) do
    case Req.post(req, url: "/networks/#{network}/connect", json: %{"Container" => container}) do
      {:ok, %{status: 200}} -> :ok
      {:ok, %{status: status, body: body}} -> {:error, {:http, status, message(body)}}
      {:error, e} -> {:error, e}
    end
  end

  @doc "Starts, stops or restarts a container."
  def container_action(req, container, action) when action in [:start, :stop, :restart] do
    case Req.post(req, url: "/containers/#{container}/#{action}") do
      {:ok, %{status: s}} when s in [204, 304] -> :ok
      {:ok, %{status: status, body: body}} -> {:error, {:http, status, message(body)}}
      {:error, e} -> {:error, e}
    end
  end

  defp message(%{"message" => m}), do: m
  defp message(body), do: inspect(body)

  @doc "All containers (running or not), as Docker lists them."
  def list_all(req) do
    case Req.get(req, url: "/containers/json", params: [all: true]) do
      {:ok, %{status: 200, body: list}} -> {:ok, list}
      {:ok, %{status: status, body: body}} -> {:error, {:http, status, message(body)}}
      {:error, e} -> {:error, e}
    end
  end

  @doc "The last `tail` log lines (stdout and stderr, with timestamps)."
  def logs(req, id, tail) do
    case Req.get(req,
           url: "/containers/#{id}/logs",
           params: [stdout: true, stderr: true, timestamps: true, tail: tail],
           decode_body: false,
           receive_timeout: 10_000
         ) do
      {:ok, %{status: 200, body: body}} -> {:ok, demux(body)}
      {:ok, %{status: status, body: body}} -> {:error, {:http, status, message(body)}}
      {:error, e} -> {:error, e}
    end
  end

  @doc """
  Docker's log stream without a TTY is framed: 8 bytes (stream 1 = stdout,
  2 = stderr, 3 zero bytes, a 32-bit big-endian length), then the payload.
  With a TTY it is plain text. Returns `[{:stdout | :stderr, line}]`.
  """
  def demux(bin) when is_binary(bin) do
    if framed?(bin), do: frames(bin, []), else: lines(:stdout, bin)
  end

  defp framed?(<<s, 0, 0, 0, _len::32, _::binary>>) when s in [1, 2], do: true
  defp framed?(_), do: false

  defp frames(<<s, 0, 0, 0, len::32, payload::binary-size(len), rest::binary>>, acc)
       when s in [1, 2] do
    stream = if s == 2, do: :stderr, else: :stdout
    frames(rest, [lines(stream, payload) | acc])
  end

  # Anything after the last whole frame (a cut stream) is shown as text.
  defp frames(rest, acc), do: (Enum.reverse(acc) |> List.flatten()) ++ lines(:stdout, rest)

  # Logs are bytes: invalid UTF-8 becomes U+FFFD, so they always encode.
  defp lines(stream, text),
    do:
      for(
        l <- text |> String.replace_invalid() |> String.split(~r/\r?\n/, trim: true),
        do: {stream, l}
      )
end
