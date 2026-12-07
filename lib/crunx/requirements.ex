defmodule Crunx.Requirements do
  @moduledoc """
  Check whether the system Crunx is running on can run containers.

  Kernels on embedded devices are configured for what the device needs, and
  that often doesn't include everything a container runtime uses. This
  module probes the running system (it doesn't need `/proc/config.gz`) and
  reports what's there:

      iex> Crunx.Requirements.report() |> IO.puts()
      [ok]       crun: crun 1.31
      [ok]       pid_namespace: PID namespaces (CONFIG_PID_NS)
      [missing]  cgroup_v2: cgroup v2 (CONFIG_CGROUPS) - not supported by this kernel
      ...

  See the [Nerves guide](nerves.md) for how to enable what's missing.
  """

  alias Crunx.{Cgroup, Runtime}

  @typedoc """
    * `:id` - what was checked
    * `:status` - `:ok`, `:missing` or `:unknown` (couldn't tell, e.g.
      because it may be a kernel module that isn't loaded yet)
    * `:required` - `true` if no container can run without it, `false` if
      only some features need it
    * `:description` - what it is, with the kernel option
    * `:detail` - what was found, or what stops working without it
  """
  @type check() :: %{
          id: atom(),
          status: :ok | :missing | :unknown,
          required: boolean(),
          description: String.t(),
          detail: String.t() | nil
        }

  @doc "Run all checks."
  @spec check() :: [check()]
  def check() do
    filesystems = filesystems()

    [
      crun(),
      root_user(),
      state_dir(),
      namespace(:mount_namespace, "mnt", "mount namespaces (CONFIG_NAMESPACES)", true, nil),
      namespace(:pid_namespace, "pid", "PID namespaces (CONFIG_PID_NS)", true, nil),
      namespace(:uts_namespace, "uts", "UTS namespaces (CONFIG_UTS_NS)", true, nil),
      namespace(:ipc_namespace, "ipc", "IPC namespaces (CONFIG_IPC_NS)", true, nil),
      namespace(
        :network_namespace,
        "net",
        "network namespaces (CONFIG_NET_NS)",
        false,
        "containers must share the host network (network: :host)"
      ),
      namespace(
        :cgroup_namespace,
        "cgroup",
        "cgroup namespaces (CONFIG_CGROUPS)",
        false,
        "Crunx.Spec.cgroup_mount/1 can't be used"
      ),
      namespace(
        :user_namespace,
        "user",
        "user namespaces (CONFIG_USER_NS)",
        false,
        "no UID/GID mappings; container root is host root (the default anyway)"
      ),
      filesystem(filesystems, :proc_fs, "proc", "procfs (CONFIG_PROC_FS)", true, nil),
      filesystem(filesystems, :sysfs, "sysfs", "sysfs (CONFIG_SYSFS)", true, nil),
      filesystem(filesystems, :tmpfs, "tmpfs", "tmpfs (CONFIG_TMPFS)", true, nil),
      filesystem(filesystems, :devpts, "devpts", "devpts (CONFIG_UNIX98_PTYS)", true, nil),
      filesystem(
        filesystems,
        :mqueue,
        "mqueue",
        "POSIX message queues (CONFIG_POSIX_MQUEUE)",
        false,
        "Crunx.Spec.mqueue_mount/1 can't be used"
      ),
      filesystem(
        filesystems,
        :overlayfs,
        "overlay",
        "overlayfs (CONFIG_OVERLAY_FS)",
        false,
        "not used by Crunx itself; needed to stack image layers or get a writable layer over a read-only rootfs"
      ),
      cgroup_v2(filesystems),
      controller(
        :pids_controller,
        "pids",
        "pids controller (CONFIG_CGROUP_PIDS)",
        "no :pids_max limit"
      ),
      controller(
        :memory_controller,
        "memory",
        "memory controller (CONFIG_MEMCG)",
        "no memory limits"
      ),
      controller(
        :cpu_controller,
        "cpu",
        "cpu controller (CONFIG_CGROUP_SCHED, CONFIG_FAIR_GROUP_SCHED, CONFIG_CFS_BANDWIDTH for :cpu_max)",
        "no CPU limits"
      ),
      cgroup_kill(),
      seccomp(),
      pivot_root()
    ]
  end

  @doc """
  Are all required checks `:ok`?
  """
  @spec ok?() :: boolean()
  def ok?(), do: Enum.all?(check(), &(not &1.required or &1.status == :ok))

  @doc "The checks that aren't `:ok`."
  @spec missing() :: [check()]
  def missing(), do: Enum.reject(check(), &(&1.status == :ok))

  @doc "The result of `check/0` as text, one line per check."
  @spec report() :: String.t()
  def report() do
    Enum.map_join(check(), "\n", fn c ->
      tag =
        case {c.status, c.required} do
          {:ok, _} -> "[ok]"
          {:missing, true} -> "[MISSING]"
          {:missing, false} -> "[missing]"
          {:unknown, _} -> "[unknown]"
        end

      detail = if c.detail, do: " - #{c.detail}", else: ""
      "#{String.pad_trailing(tag, 10)} #{c.id}: #{c.description}#{detail}"
    end)
  end

  defp result(id, status, required, description, detail) do
    %{id: id, status: status, required: required, description: description, detail: detail}
  end

  defp crun() do
    rt = Runtime.new()

    case Runtime.version(rt) do
      {:ok, version} ->
        result(:crun, :ok, true, "crun executable", "crun #{version} at #{rt.crun}")

      {:error, e} ->
        result(:crun, :missing, true, "crun executable", "#{rt.crun}: #{e.message}")
    end
  end

  defp root_user() do
    description = "running as root"

    with {:ok, status} <- File.read("/proc/self/status"),
         [_, uid] <- Regex.run(~r/^Uid:\s+\d+\s+(\d+)/m, status) do
      if uid == "0" do
        result(:root_user, :ok, true, description, nil)
      else
        result(
          :root_user,
          :missing,
          true,
          description,
          "effective uid is #{uid}; rootless containers aren't supported"
        )
      end
    else
      _ -> result(:root_user, :unknown, true, description, "can't read /proc/self/status")
    end
  end

  defp state_dir() do
    rt = Runtime.new()

    case File.mkdir_p(rt.state_dir) do
      :ok ->
        result(:state_dir, :ok, true, "writable state directory", rt.state_dir)

      {:error, reason} ->
        result(
          :state_dir,
          :missing,
          true,
          "writable state directory",
          "#{rt.state_dir}: #{reason}"
        )
    end
  end

  defp namespace(id, name, description, required, consequence) do
    if File.exists?("/proc/self/ns/#{name}") do
      result(id, :ok, required, description, nil)
    else
      result(id, :missing, required, description, consequence)
    end
  end

  defp filesystems() do
    case File.read("/proc/filesystems") do
      {:ok, data} -> data |> String.split() |> Enum.reject(&(&1 == "nodev"))
      _ -> []
    end
  end

  defp filesystem(filesystems, id, name, description, required, consequence) do
    cond do
      name in filesystems ->
        result(id, :ok, required, description, nil)

      # Could be a module that gets loaded on the first mount
      File.dir?("/lib/modules") and not required ->
        result(id, :unknown, required, description, "not loaded; " <> consequence)

      true ->
        result(id, :missing, required, description, consequence)
    end
  end

  defp cgroup_v2(filesystems) do
    description = "cgroup v2 (CONFIG_CGROUPS)"
    without = "no resource limits, pause or statistics, and weaker cleanup if the BEAM is killed"

    cond do
      Cgroup.usable?() ->
        result(
          :cgroup_v2,
          :ok,
          false,
          description,
          "mounted, containers go under #{Cgroup.root()}/crunx"
        )

      Cgroup.mounted?() ->
        result(
          :cgroup_v2,
          :missing,
          false,
          description,
          "mounted but not set up (Crunx.Cgroup.setup/1); " <> without
        )

      "cgroup2" in filesystems ->
        result(
          :cgroup_v2,
          :missing,
          false,
          description,
          "supported but not mounted (Crunx.Cgroup.setup/1); " <> without
        )

      true ->
        result(
          :cgroup_v2,
          :missing,
          false,
          description,
          "not supported by this kernel; " <> without
        )
    end
  end

  defp controller(id, name, description, consequence) do
    cond do
      name in Cgroup.delegated_controllers() ->
        result(id, :ok, false, description, nil)

      name in Cgroup.controllers() ->
        result(
          id,
          :missing,
          false,
          description,
          "available but not delegated (Crunx.Cgroup.setup/1); " <> consequence
        )

      true ->
        result(id, :missing, false, description, consequence)
    end
  end

  defp cgroup_kill() do
    description = "cgroup.kill (Linux 5.14 or later)"

    cond do
      not Cgroup.usable?() ->
        result(:cgroup_kill, :missing, false, description, "needs cgroup v2")

      File.exists?(Path.join([Cgroup.root(), "crunx", "cgroup.kill"])) ->
        result(:cgroup_kill, :ok, false, description, nil)

      true ->
        result(
          :cgroup_kill,
          :missing,
          false,
          description,
          "MuonTrap falls back to killing processes one by one"
        )
    end
  end

  defp seccomp() do
    description = "seccomp filters (CONFIG_SECCOMP, CONFIG_SECCOMP_FILTER)"

    if File.exists?("/proc/sys/kernel/seccomp/actions_avail") do
      result(:seccomp, :ok, false, description, nil)
    else
      result(:seccomp, :missing, false, description, "Crunx.Spec.seccomp/2 can't be used")
    end
  end

  # pivot_root(2) doesn't work when / is the initramfs
  defp pivot_root() do
    description = "root filesystem supports pivot_root"

    root_type =
      case File.read("/proc/mounts") do
        {:ok, mounts} -> root_fs_type(mounts)
        _ -> nil
      end

    case root_type do
      nil ->
        result(:pivot_root, :unknown, false, description, "can't read /proc/mounts")

      "rootfs" ->
        result(
          :pivot_root,
          :missing,
          false,
          description,
          "/ is an initramfs; start containers with run: [no_pivot: true]"
        )

      type ->
        result(:pivot_root, :ok, false, description, "/ is #{type}")
    end
  end

  # The last mount on / is the one that's visible
  defp root_fs_type(mounts) do
    mounts
    |> String.split("\n")
    |> Enum.map(&String.split/1)
    |> Enum.filter(&match?([_, "/", _ | _], &1))
    |> List.last()
    |> case do
      [_, "/", type | _] -> type
      _ -> nil
    end
  end
end
