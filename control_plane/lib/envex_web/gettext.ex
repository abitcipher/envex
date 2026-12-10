defmodule EnvexWeb.Gettext do
  @moduledoc """
  The console's translations (`priv/gettext/<locale>/LC_MESSAGES/*.po`).

  The English text in the code is the message id, so a missing translation
  shows English. Use `gettext/1` and friends in templates and LiveViews
  (imported by `use EnvexWeb, ...`). The locale is chosen per request by
  `EnvexWeb.Locale` from `Envex.Locales`.

  After changing texts: `mix gettext.extract --merge`, then translate the
  new empty `msgstr`s (a test fails while any is missing).
  """
  use Gettext.Backend, otp_app: :envex
end
