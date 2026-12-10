defmodule Envex.Settings.Setting do
  @moduledoc """
  One console setting. `scope` is `:browser` (a per-browser preference,
  editable) or `:server` (from the environment variable `env`, read-only).
  `options` lists the `{value, label}` pairs for `:browser` settings,
  shown as radio buttons, or as a list box with `control: :select`.
  """
  @enforce_keys [:key, :scope, :group, :label]
  defstruct [
    :key,
    :scope,
    :group,
    :label,
    :description,
    :options,
    :default,
    :env,
    secret: false,
    control: :radio
  ]
end
