# Translation completeness runs on demand: mix test --only translations
ExUnit.start(exclude: [:translations, :kind])
