defmodule Crunx.MixProject do
  use Mix.Project

  @version "0.1.0-dev"
  @source_url "https://github.com/underjord/crunx"

  def project do
    [
      app: :crunx,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      test_ignore_filters: [~r"^test/(qemu|support)/"],
      compilers: [:elixir_make | Mix.compilers()],
      make_targets: ["all"],
      make_clean: ["clean"],
      make_error_message: make_error_message(),
      # The only native code is the static crun executable. It's built once
      # per target by `mix elixir_make.precompile` and downloaded at compile
      # time so users need neither a compiler nor crun's build dependencies.
      make_precompiler: {:port, CCPrecompiler},
      make_precompiler_url: "#{@source_url}/releases/download/v#{@version}/@{artefact_filename}",
      make_precompiler_filename: "crun",
      make_precompiler_priv_paths: ["crun"],
      make_force_build: System.get_env("CRUNX_BUILD") in ["1", "true"],
      cc_precompiler: cc_precompiler(),
      deps: deps(),
      name: "Crunx",
      description: "TODO: write a proper description",
      docs: docs(),
      package: package(),
      aliases: aliases(),
      dialyzer: dialyzer()
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {Crunx.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp make_error_message do
    """
    Building crun from source failed. This only happens when there is no
    precompiled crun for your target or CRUNX_BUILD=1 is set. A source build
    needs make, cmake, gperf, python3, pkg-config, curl or wget, and a C
    compiler with a static libc. See the "Building crun from source" section
    of the README.
    """
  end

  # crun is linked statically, so one executable per CPU architecture serves
  # every libc. The musl triplets (Nerves x86_64) reuse the glibc toolchains.
  #
  # "arm-linux-gnueabihf" is what Nerves reports for both ARMv6 (rpi, rpi0)
  # and ARMv7 (rpi2, rpi3, bbb) targets, so that one is built for ARMv6 with
  # the Nerves toolchain. scripts/precompile.sh puts the toolchains in place.
  defp cc_precompiler do
    [
      only_listed_targets: true,
      compilers: %{
        {:unix, :linux} => %{
          "x86_64-linux-gnu" => "x86_64-linux-gnu-",
          "x86_64-linux-musl" => "x86_64-linux-gnu-",
          "aarch64-linux-gnu" => "aarch64-linux-gnu-",
          "aarch64-linux-musl" => "aarch64-linux-gnu-",
          "riscv64-linux-gnu" => "riscv64-linux-gnu-",
          "arm-linux-gnueabihf" => "armv6-nerves-linux-gnueabihf-",
          "armv7l-linux-gnueabihf" => "armv6-nerves-linux-gnueabihf-",
          "armv6l-linux-gnueabihf" => "armv6-nerves-linux-gnueabihf-"
        }
      }
    ]
  end

  def docs do
    [
      main: "readme",
      extras: ["README.md", "guides/nerves.md", "CHANGELOG.md", "LICENSE.md"],
      source_ref: "v#{@version}",
      source_url: @source_url,
      groups_for_modules: [
        Extending: [
          Crunx.Rootfs,
          Crunx.Rootfs.Directory,
          Crunx.Network,
          Crunx.Network.Host,
          Crunx.Network.None,
          Crunx.Network.Namespace
        ],
        "Low level": [Crunx.Runtime, Crunx.Bundle, Crunx.Cgroup, Crunx.Reaper, Crunx.Error]
      ]
    ]
  end

  def package do
    [
      name: :crunx,
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib guides Makefile checksum.exs mix.exs README.md CHANGELOG.md LICENSE.md)
    ]
  end

  def aliases do
    [
      check: [
        "hex.audit",
        "compile --warnings-as-errors --force",
        "format --check-formatted",
        "credo --strict",
        "deps.unlock --check-unused",
        "spellweaver.check",
        "dialyzer"
      ],
      precommit: [
        "hex.audit",
        "compile --warnings-as-errors --force",
        "format",
        "credo --strict",
        "deps.unlock --unused",
        "spellweaver.check",
        "dialyzer",
        "test"
      ]
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test]
    ]
  end

  def dialyzer do
    [
      plt_add_apps: [:mix],
      ignore_warnings: ".dialyzer_ignore.exs"
    ]
  end

  defp deps do
    [
      {:nstandard, "~> 0.5", runtime: false},
      {:muontrap, "~> 2.0"},
      {:elixir_make, "~> 0.10", runtime: false},
      {:cc_precompiler, "~> 0.1.11", runtime: false},
      {:igniter, "~> 0.6", only: [:dev, :test]},
      {:ex_doc, "~> 0.40", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:spellweaver, "~> 0.1.8", only: [:dev, :test], runtime: false}
    ]
  end
end
