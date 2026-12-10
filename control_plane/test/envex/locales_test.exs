defmodule Envex.LocalesTest do
  use ExUnit.Case, async: true

  alias Envex.Locales

  test "Accept-Language: by quality, region falls back to its language" do
    assert Locales.from_accept_language("de-AT,de;q=0.9,en;q=0.8") == "de"
    assert Locales.from_accept_language("xx,uk;q=0.5,fr;q=0.7") == "fr"
    assert Locales.from_accept_language("en;q=0.1, ja") == "ja"
    assert Locales.from_accept_language("pt-BR,pt") == nil
    assert Locales.from_accept_language("*") == nil
    assert Locales.from_accept_language("de;q=0") == nil
    assert Locales.from_accept_language(nil) == nil
  end

  test "Chinese is Simplified unless Traditional is asked; Norwegian is Bokmål" do
    assert Locales.from_accept_language("zh-CN") == "zh_CN"
    assert Locales.from_accept_language("zh-Hans-CN") == "zh_CN"
    assert Locales.from_accept_language("zh") == "zh_CN"
    assert Locales.from_accept_language("zh-TW,en") == "en"
    assert Locales.from_accept_language("nn-NO") == "nb"
    assert Locales.from_accept_language("no") == "nb"
  end

  test "html lang and writing direction" do
    assert Locales.html_lang("zh_CN") == "zh-CN"
    assert Locales.dir("ar") == :rtl
    assert Locales.dir("ur") == :rtl
    assert Locales.dir("yi") == :rtl
    assert Locales.dir("de") == :ltr
    assert length(Locales.codes()) == 22
  end
end
