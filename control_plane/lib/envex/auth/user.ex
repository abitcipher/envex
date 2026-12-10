defmodule Envex.Auth.User do
  @moduledoc """
  Who is signed in: the `.env` admin (`source: :env`), a local user
  (`source: :local`, `Envex.Users`) or a single sign-on user
  (`source: :oidc`, `Envex.OIDC`; `groups` from the provider).

  `id` is what a session stores (`"env:admin"`, `"local:<id>"`,
  `"oidc:<sub>"`); `version` must still match for the session to count (it
  changes with the password, role or status, or the OIDC configuration).
  `signed_in_at` limits single sign-on sessions.
  """

  @enforce_keys [:id, :name, :role, :source, :version]
  defstruct [:id, :name, :role, :source, :version, :signed_in_at, groups: []]

  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          role: Envex.Auth.Role.t(),
          source: :env | :local | :oidc,
          version: String.t(),
          signed_in_at: integer() | nil,
          groups: [String.t()]
        }
end
