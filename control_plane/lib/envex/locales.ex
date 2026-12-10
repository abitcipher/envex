defmodule Envex.Locales do
  @moduledoc """
  The console's languages: Gettext locale code, name in its own language,
  writing direction, and whether the translation is a beta (machine-made
  with fewer native references; corrections welcome).

  English is the source language and the fallback.
  """

  @default "en"

  # {code, native name, dir, beta?}
  @locales [
    {"en", "English", :ltr, false},
    {"uk", "Українська", :ltr, false},
    {"de", "Deutsch", :ltr, false},
    {"fr", "Français", :ltr, false},
    {"es", "Español", :ltr, false},
    {"it", "Italiano", :ltr, false},
    {"pl", "Polski", :ltr, false},
    {"ro", "Română", :ltr, false},
    {"tr", "Türkçe", :ltr, false},
    {"fi", "Suomi", :ltr, false},
    {"da", "Dansk", :ltr, false},
    {"lv", "Latviešu", :ltr, false},
    {"yi", "ייִדיש", :rtl, true},
    {"sv", "Svenska", :ltr, false},
    {"nb", "Norsk bokmål", :ltr, false},
    {"ar", "العربية", :rtl, false},
    {"zh_CN", "简体中文", :ltr, false},
    {"ja", "日本語", :ltr, false},
    {"hi", "हिन्दी", :ltr, false},
    {"bn", "বাংলা", :ltr, true},
    {"ur", "اردو", :rtl, true},
    {"id", "Bahasa Indonesia", :ltr, false}
  ]

  @codes Enum.map(@locales, &elem(&1, 0))

  def default, do: @default

  @doc "Every locale code, English first."
  def codes, do: @codes

  @doc "`[%{code, name, dir, beta}]` in display order."
  def all do
    for {code, name, dir, beta} <- @locales, do: %{code: code, name: name, dir: dir, beta: beta}
  end

  def known?(code), do: code in @codes

  @doc "The `lang` attribute (BCP 47): `zh_CN` → `zh-CN`."
  def html_lang(code), do: String.replace(code, "_", "-")

  def dir(code) do
    case List.keyfind(@locales, code, 0) do
      {_, _, dir, _} -> dir
      nil -> :ltr
    end
  end

  @doc """
  The best known locale for an `Accept-Language` header, or nil.
  Tags are tried by quality; a region falls back to its language
  (`de-AT` → `de`). Chinese means Simplified Chinese unless the tag asks
  for Traditional; Norwegian (`no`, `nn`) means Bokmål.
  """
  def from_accept_language(header) when is_binary(header) do
    header
    |> String.split(",")
    |> Enum.with_index()
    |> Enum.flat_map(&parse_range/1)
    |> Enum.sort_by(fn {_tag, q, i} -> {-q, i} end)
    |> Enum.find_value(fn {tag, _q, _i} -> match(tag) end)
  end

  def from_accept_language(_), do: nil

  defp parse_range({part, index}) do
    case String.split(String.trim(part), ";") do
      [tag | params] when tag not in ["", "*"] ->
        q = Enum.find_value(params, 1.0, &quality/1)
        if q > 0, do: [{String.downcase(tag), q, index}], else: []

      _ ->
        []
    end
  end

  defp quality(param) do
    with "q=" <> v <- String.trim(param),
         {q, ""} <- Float.parse(if String.contains?(v, "."), do: v, else: v <> ".0") do
      q
    else
      _ -> nil
    end
  end

  defp match(tag) do
    [lang | rest] = String.split(tag, ["-", "_"])

    cond do
      lang == "zh" -> if Enum.any?(rest, &(&1 in ~w(hant tw hk mo))), do: nil, else: "zh_CN"
      lang in ~w(no nn) -> "nb"
      lang == "ji" -> "yi"
      lang == "in" -> "id"
      known?(lang) -> lang
      true -> nil
    end
  end
end
