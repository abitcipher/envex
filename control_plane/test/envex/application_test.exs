defmodule Envex.ApplicationTest do
  use ExUnit.Case, async: true

  # The console's read APIs return defaults when a process is missing, so
  # a missing child would fail silently. Check that each one is running.
  test "console processes are supervised" do
    for name <- [Envex.History, Envex.EnvoyAdmin, Envex.Store, Envex.Planner] do
      assert GenServer.whereis(name), "#{inspect(name)} is not running"
    end
  end

  test "History records the first plan" do
    assert [_ | _] = Envex.History.plans()
  end
end
