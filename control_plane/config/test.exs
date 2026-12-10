import Config

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :envex, EnvexWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "Vg1UhQnIUGYo1pHSMySOSjTj3LBnHpUE40pqleMUtM7d6KfbjIyD4UnSy+1rIzts",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# Core processes start without providers or the xds bridge in tests; tests
# start what they need.
config :envex, :core, providers: [], start_bridge: false, start_providers: false
