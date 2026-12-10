defmodule EnvexWeb.TranslationsTest do
  @moduledoc """
  Every console language has a translation file with no fuzzy message (Gettext
  would show a fuzzy guess as if it were a translation). `mix precommit` also
  checks that the files are up to date with the code.

  New texts are written in English and translated later, in one pass: an
  untranslated message shows English. Before a release, check that nothing
  is left with `mix test --only translations`.
  """
  use ExUnit.Case, async: true

  @dir Path.expand("../../priv/gettext", __DIR__)

  test "no language has a fuzzy message" do
    assert issues(&fuzzy/1) == []
  end

  @tag :translations
  test "every language has a complete translation of every domain" do
    missing = issues(&problem/1)
    assert missing == [], Enum.join(Enum.take(missing, 30), "\n")
  end

  defp issues(check) do
    domains =
      @dir |> Path.join("*.pot") |> Path.wildcard() |> Enum.map(&Path.basename(&1, ".pot"))

    assert "default" in domains

    for locale <- Envex.Locales.codes() -- ["en"],
        domain <- domains,
        problem <- problems(locale, domain, check),
        do: "#{locale}/#{domain}: #{problem}"
  end

  defp problems(locale, domain, check) do
    path = Path.join([@dir, locale, "LC_MESSAGES", "#{domain}.po"])

    if File.exists?(path) do
      for m <- Expo.PO.parse_file!(path).messages, problem = check.(m), do: problem
    else
      ["no file"]
    end
  end

  defp fuzzy(m),
    do: if(Expo.Message.has_flag?(m, "fuzzy"), do: "fuzzy: #{IO.iodata_to_binary(m.msgid)}")

  defp problem(m) do
    id = IO.iodata_to_binary(m.msgid)

    cond do
      Expo.Message.has_flag?(m, "fuzzy") -> "fuzzy: #{id}"
      empty?(m) -> "untranslated: #{id}"
      true -> nil
    end
  end

  defp empty?(%Expo.Message.Singular{msgstr: s}), do: IO.iodata_to_binary(s) == ""

  defp empty?(%Expo.Message.Plural{msgstr: forms}),
    do: Enum.any?(forms, fn {_, s} -> IO.iodata_to_binary(s) == "" end)
end
