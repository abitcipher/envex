defmodule Envex.WasmModules do
  @moduledoc """
  The Wasm middleware modules available here: `*.wasm` in `deploy/wasm`,
  which Envoy and the control plane both see at `/etc/envex/wasm`.
  """

  @doc "Where Envoy (and envex) find the modules."
  def dir, do: Application.get_env(:envex, __MODULE__, [])[:dir] || "/etc/envex/wasm"

  @doc "Module file names, sorted."
  def list do
    case File.ls(dir()) do
      {:ok, names} -> names |> Enum.filter(&String.ends_with?(&1, ".wasm")) |> Enum.sort()
      {:error, _} -> []
    end
  end
end
