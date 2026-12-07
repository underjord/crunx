defmodule Crunx.ContainerCase do
  @moduledoc """
  Support for tests that run real containers.

  These tests don't need a container image. The root filesystem is an empty
  directory with the host's `/bin`, `/sbin`, `/lib` and `/usr` bind mounted
  read-only into it, so the container runs the host's own shell. That works
  on a development machine and on a Nerves device alike, which is the point:
  the same test files run under `mix test` and inside the qemu firmware.

  Scripts have to stick to what the Nerves BusyBox provides.
  """

  use ExUnit.CaseTemplate

  alias Crunx.Spec

  @host_dirs ~w(/bin /sbin /lib /lib64 /usr)

  using do
    quote do
      import Crunx.ContainerCase
      alias Crunx.{Container, Runtime, Spec}
    end
  end

  setup do
    rootfs = tmp_dir("rootfs")
    on_exit(fn -> remove_rootfs(rootfs) end)
    {:ok, rootfs: rootfs}
  end

  @doc """
  Tags to exclude because this system can't run those tests.
  """
  def excludes() do
    status = Map.new(Crunx.Requirements.check(), &{&1.id, &1.status})
    can_run? = Enum.all?(Crunx.Requirements.check(), &(not &1.required or &1.status == :ok))

    [
      {:container, not can_run?},
      {:cgroup, status.cgroup_v2 != :ok or status.pids_controller != :ok},
      {:memory_cgroup, status.memory_controller != :ok},
      {:seccomp, status.seccomp != :ok},
      {:network_namespace, status.network_namespace != :ok}
    ]
    |> Enum.filter(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))
  end

  @doc "A spec that runs `args` with the host's userland."
  def spec(args, opts \\ []) do
    spec = Spec.new([args: args] ++ opts)

    Enum.reduce(@host_dirs, spec, fn dir, acc ->
      if File.exists?(dir), do: Spec.bind(acc, dir, dir, [:ro, :nosuid]), else: acc
    end)
  end

  @doc "A spec that runs a shell script."
  def sh(script, opts \\ []), do: spec(["/bin/sh", "-c", script], opts)

  @doc "A script that runs until it gets SIGTERM and then exits with `status`."
  def until_term(status \\ 0),
    do: "trap 'exit #{status}' TERM; echo ready; while :; do sleep 1; done"

  @doc "A fresh container ID."
  def unique_id(prefix \\ "t"),
    do: "#{prefix}#{System.unique_integer([:positive])}-#{:rand.uniform(99_999)}"

  @doc "Create an empty directory under the tmp dir."
  def tmp_dir(name) do
    dir = Path.join(System.tmp_dir!(), "crunx-test-#{name}-#{unique_id()}")
    File.mkdir_p!(dir)
    # The BEAM's umask on Nerves is 077. A rootfs has to be traversable by
    # the container's user, which isn't always root.
    File.chmod!(dir, 0o755)
    dir
  end

  # The rootfs only ever contains the empty directories crun made as mount
  # points. Remove exactly those and nothing recursive: if a bind mount ever
  # leaked into the host's mount namespace, a recursive delete would walk
  # into the host's /usr.
  defp remove_rootfs(rootfs) do
    for dir <-
          ~w(dev/pts dev/shm dev/mqueue sys/fs/cgroup sys/fs) ++ ~w(dev proc sys tmp data etc) do
      File.rmdir(Path.join(rootfs, dir))
    end

    for dir <- @host_dirs, do: File.rmdir(Path.join(rootfs, dir))
    File.rmdir(rootfs)
  end

  @doc "Is a process with this host pid alive?"
  def os_pid_alive?(pid), do: File.exists?("/proc/#{pid}")

  @doc "Poll until `fun` returns a truthy value."
  def wait_until(fun, timeout \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    cond do
      value = fun.() ->
        value

      System.monotonic_time(:millisecond) > deadline ->
        ExUnit.Assertions.flunk("condition not met in time")

      true ->
        Process.sleep(50)
        do_wait_until(fun, deadline)
    end
  end

  @doc "Wait for an output line containing `text` from a container started with `output: {:send, self()}`."
  defmacro assert_output(id, text, timeout \\ 30_000) do
    quote do
      Crunx.ContainerCase.receive_output(unquote(id), unquote(text), unquote(timeout))
    end
  end

  def receive_output(id, text, timeout) do
    receive do
      {:crunx, ^id, {:output, line}} ->
        if line =~ text, do: line, else: receive_output(id, text, timeout)
    after
      timeout -> ExUnit.Assertions.flunk("no output matching #{inspect(text)} from #{id}")
    end
  end
end
