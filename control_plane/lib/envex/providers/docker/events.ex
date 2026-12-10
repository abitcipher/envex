defmodule Envex.Providers.Docker.Events do
  @moduledoc "Pure: classifies Docker events into provider actions."

  @drain_signals ~w(2 3 9 15 SIGINT SIGQUIT SIGKILL SIGTERM)

  @type action :: {:refresh, String.t()} | {:drain, String.t()} | {:remove, String.t()} | :ignore

  @doc "Splits a buffer of newline-delimited JSON into events and the incomplete rest."
  @spec split(binary()) :: {[map()], binary()}
  def split(buffer) do
    {lines, [rest]} = buffer |> String.split("\n") |> Enum.split(-1)

    events =
      for line <- lines, line != "", {:ok, ev} <- [Jason.decode(line)], do: ev

    {events, rest}
  end

  @spec classify(map()) :: action()
  def classify(%{"Type" => "container", "Action" => action, "Actor" => %{"ID" => id} = actor}) do
    cond do
      action in ~w(start unpause restart rename update) ->
        {:refresh, id}

      String.starts_with?(action, "health_status") ->
        {:refresh, id}

      # `docker stop` sends kill(SIGTERM) before die: stop new requests first.
      action == "kill" and get_in(actor, ["Attributes", "signal"]) in @drain_signals ->
        {:drain, id}

      action in ~w(die stop pause destroy oom) ->
        {:remove, id}

      true ->
        :ignore
    end
  end

  def classify(%{
        "Type" => "network",
        "Action" => action,
        "Actor" => %{"Attributes" => %{"container" => id}}
      })
      when action in ~w(connect disconnect),
      do: {:refresh, id}

  def classify(_), do: :ignore
end
