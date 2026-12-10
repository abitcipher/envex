defmodule EnvexWeb.Gettext.Plural do
  @moduledoc """
  Plural rules: Gettext's (from CLDR), plus Yiddish (`yi`), which it
  lacks: one form for 1, another for the rest, as in English.
  """
  @behaviour Gettext.Plural

  @yi "nplurals=2; plural=(n != 1);"

  @impl true
  def init(%{locale: "yi"} = ctx),
    do: Gettext.Plural.init(Map.put_new(ctx, :plural_forms_header, @yi))

  def init(ctx), do: Gettext.Plural.init(ctx)

  @impl true
  def nplurals("yi"), do: 2
  def nplurals(info), do: Gettext.Plural.nplurals(info)

  @impl true
  def plural("yi", n), do: if(n == 1, do: 0, else: 1)
  def plural(info, n), do: Gettext.Plural.plural(info, n)

  @impl true
  def plural_forms_header("yi"), do: @yi
  def plural_forms_header(locale), do: Gettext.Plural.plural_forms_header(locale)
end
