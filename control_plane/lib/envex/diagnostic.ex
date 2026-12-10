defmodule Envex.Diagnostic do
  @moduledoc """
  A problem found while turning workloads into routing state. Diagnostics are
  data: they never crash the pipeline or block other routes, and the UI shows
  them next to the object they concern.
  """

  @type level :: :error | :warning
  @type t :: %__MODULE__{
          level: level(),
          code: atom(),
          message: String.t(),
          workload: String.t() | nil,
          route: String.t() | nil,
          policy: String.t() | nil
        }

  @derive Jason.Encoder
  defstruct [:level, :code, :message, :workload, :route, :policy]

  def error(code, message, ctx \\ []), do: new(:error, code, message, ctx)
  def warning(code, message, ctx \\ []), do: new(:warning, code, message, ctx)

  defp new(level, code, message, ctx) do
    %__MODULE__{
      level: level,
      code: code,
      message: message,
      workload: ctx[:workload],
      route: ctx[:route],
      policy: ctx[:policy]
    }
  end
end
