defmodule CrunxQemu.Runner do
  @moduledoc """
  Runs Crunx's integration tests on the device and prints the outcome to
  the console, where the host side of the test (test/qemu_test.exs) is
  reading along.

  The test files are the same ones `mix test` runs on the host. They're
  embedded at compile time and compiled on the device.
  """

  @crunx_test Path.expand("../../..", __DIR__)

  files =
    [Path.join(@crunx_test, "support/container_case.ex")] ++
      Enum.sort(Path.wildcard(Path.join(@crunx_test, "integration/*_test.exs")))

  for file <- files, do: @external_resource(file)

  @files Enum.map(files, &{Path.basename(&1), File.read!(&1)})

  # Recompile when test files are added or removed
  def __mix_recompile__?() do
    current =
      [Path.join(@crunx_test, "support/container_case.ex")] ++
        Enum.sort(Path.wildcard(Path.join(@crunx_test, "integration/*_test.exs")))

    Enum.map(current, &Path.basename/1) != Enum.map(@files, &elem(&1, 0))
  end

  @marker "CRUNX_QEMU"

  def run_and_poweroff() do
    result =
      try do
        run()
      catch
        kind, reason ->
          IO.puts(Exception.format(kind, reason, __STACKTRACE__))
          %{total: 0, failures: 1, excluded: 0, skipped: 0, crashed: true}
      end

    IO.puts(
      "\n#{@marker}_RESULT total=#{result.total} failures=#{result.failures} " <>
        "excluded=#{result.excluded} skipped=#{result.skipped}"
    )

    Process.sleep(500)
    Nerves.Runtime.poweroff()
  end

  def run() do
    IO.puts("\n#{@marker}_BEGIN")
    IO.puts(Crunx.Requirements.report())
    IO.puts("")

    dir = Path.join(System.tmp_dir!(), "crunx_qemu_tests")
    File.mkdir_p!(dir)

    paths =
      for {name, content} <- @files do
        path = Path.join(dir, name)
        File.write!(path, content)
        path
      end

    # Emulated without KVM this is slow. Be generous.
    # container_case.ex is compiled here rather than into the firmware so
    # that there's one copy of it
    [support | tests] = paths
    Code.require_file(support)

    ExUnit.start(
      autorun: false,
      colors: [enabled: false],
      timeout: 300_000,
      max_cases: 1,
      exclude: [:host_only | Crunx.ContainerCase.excludes()],
      trace: true
    )

    Enum.each(tests, &Code.require_file/1)
    ExUnit.run()
  end
end
