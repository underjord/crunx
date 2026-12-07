import Config

Application.start(:nerves_bootstrap)

config :nerves, source_date_epoch: "1787226272"

if Mix.target() != :host do
  config :shoehorn, init: [:nerves_runtime]
  config :nerves_runtime, startup_guard_enabled: false
  config :logger, level: :info
end
