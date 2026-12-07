defmodule Crunx.QemuTest do
  @moduledoc """
  Runs the integration tests on a Nerves device: the firmware in test/qemu
  is built for qemu_aarch64, booted in qemu-system-aarch64 and runs the files
  in test/integration against the stock Nerves kernel and userland. It
  prints its results on the console and powers off.

      mix test --only qemu

  Needs qemu-system-aarch64 and fwup. Without KVM for aarch64 (that is, on
  any x86 machine) the device is fully emulated, so this takes a few minutes
  on top of the firmware build.
  """
  use ExUnit.Case, async: false

  @moduletag :qemu
  @moduletag timeout: :timer.minutes(60)

  @project Path.expand("qemu", __DIR__)
  @boot_timeout :timer.minutes(20)

  setup_all do
    for tool <- ["qemu-system-aarch64", "fwup"] do
      System.find_executable(tool) || flunk("#{tool} is needed for the qemu tests")
    end

    :ok
  end

  test "the integration tests pass on qemu_aarch64" do
    mix!(["deps.get"])
    mix!(["firmware"])

    # The system's own task writes the disk image and knows where its
    # bootloader is.
    gen = mix!(["nerves.gen.qemu"])
    [_, bootloader] = Regex.run(~r/-kernel (\S+)/, gen) || flunk("no bootloader in:\n#{gen}")
    disk = Path.join(@project, "virtual-disk.img")
    assert File.exists?(disk)

    log = boot(bootloader, disk)
    File.write!(Path.join(@project, "console.log"), log)

    assert log =~ "CRUNX_QEMU_BEGIN", "the test runner didn't start:\n#{tail(log)}"

    case Regex.run(
           ~r/CRUNX_QEMU_RESULT total=(\d+) failures=(\d+) excluded=(\d+) skipped=(\d+)/,
           log
         ) do
      [_, total, failures, excluded, _skipped] ->
        IO.puts("qemu_aarch64: #{total} tests, #{failures} failures, #{excluded} excluded")
        assert String.to_integer(total) > 0
        assert failures == "0", "tests failed on the device:\n#{tests_output(log)}"

        # The stock system has everything but user namespaces. If container
        # or cgroup tests were excluded there, something regressed.
        report = report(log)
        refute report =~ "[MISSING]", report
        assert report =~ ~r/\[ok\]\s+cgroup_v2/, report
        assert report =~ ~r/\[ok\]\s+seccomp/, report

      nil ->
        flunk("the device didn't report a result:\n#{tail(log)}")
    end
  end

  defp mix!(args) do
    # The firmware project is its own Mix project with its own environment
    env = [{"MIX_TARGET", "qemu_aarch64"}, {"MIX_ENV", "dev"}, {"MIX_BUILD_PATH", nil}]

    case System.cmd("mix", args, cd: @project, env: env, stderr_to_stdout: true) do
      {out, 0} ->
        out

      {out, status} ->
        flunk("mix #{Enum.join(args, " ")} exited with #{status}:\n#{tail(out, 4000)}")
    end
  end

  defp boot(bootloader, disk) do
    args =
      ~w(-machine virt -cpu cortex-a53 -smp 2 -m 512M -nographic -no-reboot) ++
        ["-kernel", bootloader] ++
        ~w(-netdev user,id=eth0 -device virtio-net-device,netdev=eth0,mac=fe:db:ed:de:d0:01) ++
        ~w(-global virtio-mmio.force-legacy=false) ++
        ["-drive", "if=none,file=#{disk},format=raw,id=vdisk"] ++
        ~w(-device virtio-blk-device,drive=vdisk,bus=virtio-mmio-bus.0)

    # qemu wants a stdin that stays open. `tail -f /dev/null` gives it one
    # without wiring it to ours.
    script = ~s(tail -f /dev/null | "$@")

    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-c", script, "sh", System.find_executable("qemu-system-aarch64") | args]
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    deadline = System.monotonic_time(:millisecond) + @boot_timeout

    try do
      collect(port, "", deadline)
    after
      # Whatever happened, don't leave an emulator running
      System.cmd("pkill", ["-P", Integer.to_string(os_pid)], stderr_to_stdout: true)
    end
  end

  defp collect(port, acc, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        acc = acc <> data

        # The device powers off after the result, but there's no reason to
        # wait for that.
        if acc =~ ~r/CRUNX_QEMU_RESULT .*\n/, do: clean(acc), else: collect(port, acc, deadline)

      {^port, {:exit_status, _}} ->
        clean(acc)
    after
      remaining -> clean(acc) <> "\n(timed out waiting for the device)"
    end
  end

  # Drop terminal escapes and the IEx prompt that shares the console
  defp clean(log) do
    log
    |> String.replace(~r/\e\[[0-9;]*[A-Za-z]/, "")
    |> String.replace("\r", "")
    |> String.replace(~r/^iex\(\d+\)> /m, "")
    |> String.replace_invalid()
  end

  defp report(log) do
    log
    |> String.split("\n")
    |> Enum.filter(&(&1 =~ ~r/^\[(ok|missing|MISSING|unknown)\]/))
    |> Enum.join("\n")
  end

  defp tests_output(log) do
    case String.split(log, "CRUNX_QEMU_BEGIN", parts: 2) do
      [_, tests] -> tests
      _ -> tail(log)
    end
  end

  defp tail(text, bytes \\ 3000), do: String.slice(text, -bytes, bytes)
end
