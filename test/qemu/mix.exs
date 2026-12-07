defmodule CrunxQemu.MixProject do
  use Mix.Project

  # Firmware that runs Crunx's integration tests on a device. It is built for
  # qemu_aarch64 and booted by test/qemu_test.exs (`mix test --only qemu`).

  @app :crunx_qemu
  @all_targets [:qemu_aarch64]

  def project do
    [
      app: @app,
      version: "0.1.0",
      elixir: "~> 1.18",
      archives: [nerves_bootstrap: "~> 1.14"],
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: [{@app, release()}]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :runtime_tools, :ex_unit],
      mod: {CrunxQemu.Application, []}
    ]
  end

  def cli do
    [preferred_targets: [run: :host, test: :host]]
  end

  defp deps do
    [
      {:crunx, path: "../.."},
      {:nerves, "~> 1.13", runtime: false},
      {:shoehorn, "~> 0.9.1"},
      {:nerves_runtime, "~> 0.13.12"},
      {:nerves_system_qemu_aarch64, "~> 0.5.5", runtime: false, targets: :qemu_aarch64}
    ]
  end

  def release do
    [
      overwrite: true,
      cookie: "#{@app}_cookie",
      include_erts: &Nerves.Release.erts/0,
      steps: [&Nerves.Release.init/1, :assemble],
      strip_beams: false
    ]
  end

  def all_targets, do: @all_targets
end
