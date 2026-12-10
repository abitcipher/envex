defmodule EnvexWeb.Roles do
  @moduledoc "Role names and what each one may do, as the console shows them."

  use Gettext, backend: EnvexWeb.Gettext

  def label(:admin), do: gettext("Admin")
  def label(:operator), do: gettext("Operator")
  def label(:viewer), do: gettext("Viewer")

  def describe(:admin), do: gettext("Everything, including users, API tokens and servers.")

  def describe(:operator),
    do: gettext("Changes routing: the Connector, disabling routes, Docker actions.")

  def describe(:viewer), do: gettext("Sees everything, changes nothing.")

  @doc "`{value, label}` options for a role select."
  def options,
    do: for(r <- Envex.Auth.Role.all() |> Enum.reverse(), do: {Atom.to_string(r), label(r)})
end
