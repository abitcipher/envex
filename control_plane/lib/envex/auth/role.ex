defmodule Envex.Auth.Role do
  @moduledoc """
  Console roles, from least to most rights:

  * `:viewer`: sees everything (topology, traffic, requests, config), changes nothing.
  * `:operator`: also changes routing: the Connector, disabling routes,
    Docker actions.
  * `:admin`: also manages access and servers: users, API tokens, remote
    servers.

  What each action needs is `Envex.Auth.can?/2`.
  """

  @type t :: :viewer | :operator | :admin

  @roles [:viewer, :operator, :admin]

  def all, do: @roles

  @doc "A role from its name (atom or string)."
  def cast(role) when role in @roles, do: {:ok, role}

  def cast(role) when is_binary(role) do
    case Enum.find(@roles, &(Atom.to_string(&1) == role)) do
      nil -> {:error, "Unknown role."}
      r -> {:ok, r}
    end
  end

  def cast(_), do: {:error, "Unknown role."}

  @doc "Does `role` include the rights of `needed`?"
  def at_least?(role, needed), do: rank(role) >= rank(needed)

  defp rank(:viewer), do: 0
  defp rank(:operator), do: 1
  defp rank(:admin), do: 2
  defp rank(_), do: -1
end
