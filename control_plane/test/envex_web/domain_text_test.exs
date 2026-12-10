defmodule EnvexWeb.DomainTextTest do
  use ExUnit.Case, async: false

  alias EnvexWeb.DomainText

  setup do
    on_exit(fn -> Gettext.put_locale(EnvexWeb.Gettext, "en") end)
  end

  # Fills every placeholder with a distinct value ("count" gets a number).
  defp fill(pattern) do
    Regex.replace(~r/%\{(\w+)\}/, pattern, fn _, key ->
      if key == "count", do: "3", else: "v_#{key}"
    end)
  end

  defp bindings(pattern) do
    ~r/%\{(\w+)\}/
    |> Regex.scan(pattern)
    |> Enum.map(fn [_, k] -> k end)
    |> Enum.uniq()
    |> Enum.reject(&(&1 == "count"))
    |> Map.new(&{String.to_atom(&1), value("v_#{&1}")})
  end

  # Right-to-left languages isolate the values (see DomainText).
  defp value(v) do
    if Envex.Locales.dir(Gettext.get_locale(EnvexWeb.Gettext)) == :rtl,
      do: "\u2068" <> v <> "\u2069",
      else: v
  end

  defp expected({one, many}, pattern),
    do: Gettext.dngettext(EnvexWeb.Gettext, "domain", one, many, 3, bindings(pattern))

  defp expected(msgid, pattern),
    do: Gettext.dgettext(EnvexWeb.Gettext, "domain", msgid, bindings(pattern))

  test "every template round-trips in every locale" do
    for locale <- Envex.Locales.codes() -- ["en"] do
      Gettext.put_locale(EnvexWeb.Gettext, locale)

      for {msgid, pattern} <- DomainText.patterns() do
        assert DomainText.dt(fill(pattern)) == expected(msgid, pattern),
               "#{locale}: #{pattern}"
      end
    end
  end

  test "English stays as it is, and unknown text passes through" do
    assert DomainText.dt("no Envoy connected") == "no Envoy connected"
    Gettext.put_locale(EnvexWeb.Gettext, "de")
    assert DomainText.dt("something envex never says") == "something envex never says"
    assert DomainText.dt(nil) == nil
  end

  test "nested and composite messages are translated part by part" do
    Gettext.put_locale(EnvexWeb.Gettext, "de")
    tr = &Gettext.dgettext(EnvexWeb.Gettext, "domain", &1)

    # "policy p: <why>" (a prefix, then a nested message)
    msg = "policy p: give at least one origin"

    assert DomainText.dt(msg) ==
             "#{DomainText.dt("policy p")}: #{tr.("give at least one origin")}"

    # A template whose value is itself a message
    why = "the image exposes no port"

    assert DomainText.dt("set edge.port: " <> why) ==
             Gettext.dgettext(EnvexWeb.Gettext, "domain", "set edge.port: %{why}", why: tr.(why))

    # " · " segments with a plural
    assert DomainText.dt("+1 route · 2 diagnostic error(s)") ==
             "+1 Route · " <>
               Gettext.dngettext(
                 EnvexWeb.Gettext,
                 "domain",
                 "%{count} diagnostic error",
                 "%{count} diagnostic errors",
                 2
               )
  end

  test "a routing change summary is translated item by item" do
    Gettext.put_locale(EnvexWeb.Gettext, "de")

    assert DomainText.dt("+5 endpoints, −1 route, ~2 services") ==
             "+5 Endpunkte, −1 Route, ~2 Dienste"

    # Other text with ", " is not split this way.
    assert DomainText.dt("a, b") == "a, b"
  end

  test "real diagnostics from the label parser translate" do
    Gettext.put_locale(EnvexWeb.Gettext, "de")

    {:ok, _, diags} =
      Envex.Labels.parse(%{"edge.enable" => "true", "edge.host" => "a.test", "edge.port" => "x"})

    for d <- diags do
      refute DomainText.dt(d.message) == d.message, d.message
    end
  end

  test "in right-to-left languages, values keep their own order" do
    Gettext.put_locale(EnvexWeb.Gettext, "ar")
    out = DomainText.dt("rate limit 10/s")
    assert out =~ "\u206810/s\u2069"

    Gettext.put_locale(EnvexWeb.Gettext, "de")
    refute DomainText.dt("rate limit 10/s") =~ "\u2068"
  end
end
