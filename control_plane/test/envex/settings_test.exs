defmodule Envex.SettingsTest do
  use ExUnit.Case, async: true

  alias Envex.Settings

  test "every setting is complete and belongs to a known group" do
    groups = Settings.groups() |> Enum.map(&elem(&1, 0)) |> MapSet.new()

    for s <- Settings.all() do
      assert MapSet.member?(groups, s.group), "#{s.key}: unknown group #{s.group}"
      assert s.scope in [:browser, :server]
      if s.scope == :browser, do: assert([_, _ | _] = s.options)
      if s.scope == :server, do: assert(is_binary(s.env) and is_binary(s.default))
    end

    keys = Enum.map(Settings.all(), & &1.key)
    assert keys == Enum.uniq(keys)
  end

  test "cast keeps valid values and replaces anything else with defaults" do
    assert %{"theme" => "dark", "topology_view" => "classic"} =
             Settings.cast(%{"theme" => "dark", "topology_view" => "classic"})

    assert Settings.cast(%{"theme" => "neon", "evil" => "x", "topology_view" => 1}) ==
             Settings.defaults()

    assert Settings.cast(nil) == Settings.defaults()
    refute Map.has_key?(Settings.cast(%{"evil" => "x"}), "evil")
  end

  test "put validates one change" do
    prefs = Settings.defaults()
    assert {:ok, %{"theme" => "light"}} = Settings.put(prefs, "theme", "light")
    assert :error = Settings.put(prefs, "theme", "neon")
    assert :error = Settings.put(prefs, "label_prefix", "x.")
  end

  test "server values report their source" do
    values =
      Settings.server_values(fn
        "ENVEX_LABEL_PREFIX" -> "acme."
        _ -> nil
      end)

    assert %{value: "acme.", source: :env} =
             Enum.find(values, &(&1.setting.key == "label_prefix"))

    assert %{value: "envex_edge", source: :default} =
             Enum.find(values, &(&1.setting.key == "edge_network"))
  end
end
