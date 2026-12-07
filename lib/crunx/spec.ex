defmodule Crunx.Spec do
  @moduledoc """
  Build [OCI runtime configurations](https://github.com/opencontainers/runtime-spec/blob/main/config.md)
  (`config.json`) as plain Elixir maps.

  A spec is a map with string keys that mirrors the JSON document crun
  consumes. `new/1` returns a conservative starting point and the rest of
  this module is a set of small, pipeable transformations:

      Crunx.Spec.new(rootfs: "/data/images/alpine", args: ["sleep", "60"])
      |> Crunx.Spec.hostname("worker")
      |> Crunx.Spec.env("MODE", "production")
      |> Crunx.Spec.bind("/data/shared", "/shared", [:ro])
      |> Crunx.Spec.capabilities(["CAP_NET_BIND_SERVICE"])

  Because the result is an ordinary map nothing stops you from reaching in
  with `put_in/3`, `put/3` or `merge/2` for the parts of the specification
  that don't have a helper.

  ## Defaults

  `new/1` aims to work on a stock Nerves kernel, so it is a bit smaller than
  what `runc spec` generates:

    * Namespaces: `pid`, `ipc`, `uts`, `mount` and `network` (an empty
      network namespace with only a down `lo`)
    * Mounts: `/proc`, `/dev` (tmpfs), `/dev/pts`, `/dev/shm` and a read-only
      `/sys`. No `/dev/mqueue` and no `/sys/fs/cgroup` since those need
      kernel options that are often off. See `mqueue_mount/1` and
      `cgroup_mount/1`.
    * A read-only root filesystem
    * Root user with the three capabilities `runc spec` grants and
      `noNewPrivileges` set
    * No seccomp profile. See `seccomp/2`.
  """

  @typedoc "An OCI runtime configuration. Keys are strings."
  @type t() :: %{optional(String.t()) => term()}

  @type namespace() :: :pid | :network | :mount | :ipc | :uts | :user | :cgroup | :time
  @type hook_stage() ::
          :prestart
          | :create_runtime
          | :create_container
          | :start_container
          | :poststart
          | :poststop

  @oci_version "1.0.2"

  @default_caps ["CAP_AUDIT_WRITE", "CAP_KILL", "CAP_NET_BIND_SERVICE"]
  @cap_sets ["bounding", "effective", "permitted", "inheritable", "ambient"]

  @default_path "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

  @masked_paths [
    "/proc/acpi",
    "/proc/asound",
    "/proc/kcore",
    "/proc/keys",
    "/proc/latency_stats",
    "/proc/timer_list",
    "/proc/timer_stats",
    "/proc/sched_debug",
    "/proc/scsi",
    "/sys/firmware"
  ]

  @readonly_paths [
    "/proc/bus",
    "/proc/fs",
    "/proc/irq",
    "/proc/sys",
    "/proc/sysrq-trigger"
  ]

  @namespace_names %{
    pid: "pid",
    network: "network",
    mount: "mount",
    ipc: "ipc",
    uts: "uts",
    user: "user",
    cgroup: "cgroup",
    time: "time"
  }

  @hook_names %{
    prestart: "prestart",
    create_runtime: "createRuntime",
    create_container: "createContainer",
    start_container: "startContainer",
    poststart: "poststart",
    poststop: "poststop"
  }

  @doc """
  Return a new spec.

  Options:

    * `:rootfs` - path to the root filesystem. Relative paths are relative to
      the bundle directory. Defaults to `"rootfs"`.
    * `:args` - the command to run. Defaults to `["sh"]`.
    * `:env` - a map or list of `{name, value}` pairs added to the default
      environment (`PATH` and `TERM`)
    * `:cwd` - working directory in the container. Defaults to `"/"`.
    * `:hostname` - the container's hostname
    * `:readonly` - mount the root filesystem read-only. Defaults to `true`.
    * `:terminal` - allocate a pseudo terminal. Defaults to `false`. Crunx
      doesn't provide a console socket, so only set this if you're driving
      crun yourself.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    spec = %{
      "ociVersion" => @oci_version,
      "process" => %{
        "terminal" => Keyword.get(opts, :terminal, false),
        "user" => %{"uid" => 0, "gid" => 0},
        "args" => Keyword.get(opts, :args, ["sh"]),
        "env" => ["PATH=#{@default_path}", "TERM=xterm"],
        "cwd" => Keyword.get(opts, :cwd, "/"),
        "capabilities" => Map.new(@cap_sets, &{&1, @default_caps}),
        "rlimits" => [%{"type" => "RLIMIT_NOFILE", "hard" => 1024, "soft" => 1024}],
        "noNewPrivileges" => true
      },
      "root" => %{
        "path" => Keyword.get(opts, :rootfs, "rootfs"),
        "readonly" => Keyword.get(opts, :readonly, true)
      },
      "mounts" => default_mounts(),
      "linux" => %{
        "namespaces" => Enum.map(~w(pid ipc uts mount network), &%{"type" => &1}),
        "maskedPaths" => @masked_paths,
        "readonlyPaths" => @readonly_paths
      }
    }

    spec = Enum.reduce(Keyword.get(opts, :env, []), spec, fn {k, v}, acc -> env(acc, k, v) end)

    case Keyword.get(opts, :hostname) do
      nil -> spec
      name -> hostname(spec, name)
    end
  end

  defp default_mounts() do
    [
      %{"destination" => "/proc", "type" => "proc", "source" => "proc"},
      %{
        "destination" => "/dev",
        "type" => "tmpfs",
        "source" => "tmpfs",
        "options" => ["nosuid", "strictatime", "mode=755", "size=65536k"]
      },
      %{
        "destination" => "/dev/pts",
        "type" => "devpts",
        "source" => "devpts",
        "options" => ["nosuid", "noexec", "newinstance", "ptmxmode=0666", "mode=0620", "gid=5"]
      },
      %{
        "destination" => "/dev/shm",
        "type" => "tmpfs",
        "source" => "shm",
        "options" => ["nosuid", "noexec", "nodev", "mode=1777", "size=65536k"]
      },
      %{
        "destination" => "/sys",
        "type" => "sysfs",
        "source" => "sysfs",
        "options" => ["nosuid", "noexec", "nodev", "ro"]
      }
    ]
  end

  ## Process

  @doc "Set the command and arguments to run."
  @spec args(t(), [String.t()]) :: t()
  def args(spec, [_ | _] = args) do
    Enum.each(args, &string!(&1, "argument"))
    put(spec, ["process", "args"], args)
  end

  @doc """
  Set an environment variable, replacing any earlier value for `name`.
  """
  @spec env(t(), String.t() | atom(), String.t()) :: t()
  def env(spec, name, value) do
    name = to_string(name)
    value = to_string(value)

    if name == "" or String.contains?(name, ["=", "\0"]) or String.contains?(value, "\0") do
      raise ArgumentError, "invalid environment variable #{inspect(name)}"
    end

    update(spec, ["process", "env"], [], fn env ->
      Enum.reject(env, &String.starts_with?(&1, name <> "=")) ++ ["#{name}=#{value}"]
    end)
  end

  @doc "Set several environment variables from a map or keyword list."
  @spec env(t(), Enumerable.t()) :: t()
  def env(spec, vars), do: Enum.reduce(vars, spec, fn {k, v}, acc -> env(acc, k, v) end)

  @doc "Set the working directory. It must be an absolute path."
  @spec cwd(t(), String.t()) :: t()
  def cwd(spec, "/" <> _ = path), do: put(spec, ["process", "cwd"], path)
  def cwd(_spec, path), do: raise(ArgumentError, "cwd must be absolute, got: #{inspect(path)}")

  @doc """
  Set the user the process runs as.

  Options: `:additional_gids` (list of integers) and `:umask`.
  """
  @spec user(t(), non_neg_integer(), non_neg_integer(), keyword()) :: t()
  def user(spec, uid, gid, opts \\ []) when is_integer(uid) and is_integer(gid) do
    user =
      %{"uid" => uid, "gid" => gid}
      |> put_opt("additionalGids", opts[:additional_gids])
      |> put_opt("umask", opts[:umask])

    put(spec, ["process", "user"], user)
  end

  @doc "Set whether crun should allocate a pseudo terminal."
  @spec terminal(t(), boolean()) :: t()
  def terminal(spec, bool) when is_boolean(bool), do: put(spec, ["process", "terminal"], bool)

  @doc "Set `noNewPrivileges` (on by default)."
  @spec no_new_privileges(t(), boolean()) :: t()
  def no_new_privileges(spec, bool) when is_boolean(bool),
    do: put(spec, ["process", "noNewPrivileges"], bool)

  @doc "Set the OOM score adjustment (-1000..1000)."
  @spec oom_score_adj(t(), integer()) :: t()
  def oom_score_adj(spec, adj) when adj in -1000..1000,
    do: put(spec, ["process", "oomScoreAdj"], adj)

  @doc """
  Set a resource limit like `"RLIMIT_NOFILE"`. `hard` defaults to `soft`.
  """
  @spec rlimit(t(), String.t(), non_neg_integer(), non_neg_integer() | nil) :: t()
  def rlimit(spec, "RLIMIT_" <> _ = type, soft, hard \\ nil) when is_integer(soft) do
    limit = %{"type" => type, "soft" => soft, "hard" => hard || soft}

    update(spec, ["process", "rlimits"], [], fn limits ->
      Enum.reject(limits, &(&1["type"] == type)) ++ [limit]
    end)
  end

  @doc """
  Set the capabilities in all five sets (bounding, effective, permitted,
  inheritable and ambient).

  Pass a list of names like `"CAP_NET_ADMIN"` (the `CAP_` prefix is added if
  missing and atoms are accepted), or `:none` to drop everything.
  """
  @spec capabilities(t(), [String.t() | atom()] | :none) :: t()
  def capabilities(spec, :none), do: capabilities(spec, [])

  def capabilities(spec, caps) when is_list(caps) do
    caps = caps |> Enum.map(&cap_name/1) |> Enum.uniq()
    put(spec, ["process", "capabilities"], Map.new(@cap_sets, &{&1, caps}))
  end

  @doc "Add one capability to all sets."
  @spec add_capability(t(), String.t() | atom()) :: t()
  def add_capability(spec, cap) do
    cap = cap_name(cap)

    update(spec, ["process", "capabilities"], %{}, fn sets ->
      Map.new(@cap_sets, fn set -> {set, Enum.uniq(Map.get(sets, set, []) ++ [cap])} end)
    end)
  end

  @doc "Remove one capability from all sets."
  @spec drop_capability(t(), String.t() | atom()) :: t()
  def drop_capability(spec, cap) do
    cap = cap_name(cap)

    update(spec, ["process", "capabilities"], %{}, fn sets ->
      Map.new(sets, fn {set, caps} -> {set, List.delete(caps, cap)} end)
    end)
  end

  defp cap_name(cap) do
    name = cap |> to_string() |> String.upcase()
    name = if String.starts_with?(name, "CAP_"), do: name, else: "CAP_" <> name

    if name =~ ~r/^CAP_[A-Z_]+$/ do
      name
    else
      raise ArgumentError, "invalid capability #{inspect(cap)}"
    end
  end

  @doc "Set the AppArmor profile for the process."
  @spec apparmor_profile(t(), String.t()) :: t()
  def apparmor_profile(spec, profile), do: put(spec, ["process", "apparmorProfile"], profile)

  @doc "Set the SELinux label for the process."
  @spec selinux_label(t(), String.t()) :: t()
  def selinux_label(spec, label), do: put(spec, ["process", "selinuxLabel"], label)

  ## Root filesystem and mounts

  @doc """
  Set the root filesystem path.

  Options: `:readonly` (boolean).
  """
  @spec rootfs(t(), String.t(), keyword()) :: t()
  def rootfs(spec, path, opts \\ []) when is_binary(path) do
    spec = put(spec, ["root", "path"], path)

    case Keyword.fetch(opts, :readonly) do
      {:ok, ro} when is_boolean(ro) -> put(spec, ["root", "readonly"], ro)
      :error -> spec
    end
  end

  @doc "Set whether the root filesystem is read-only."
  @spec readonly_rootfs(t(), boolean()) :: t()
  def readonly_rootfs(spec, bool) when is_boolean(bool),
    do: put(spec, ["root", "readonly"], bool)

  @doc """
  Set the root filesystem mount propagation (`"private"`, `"slave"`,
  `"shared"` or `"unbindable"`).
  """
  @spec rootfs_propagation(t(), String.t()) :: t()
  def rootfs_propagation(spec, mode)
      when mode in ~w(private rprivate slave rslave shared rshared unbindable),
      do: put(spec, ["linux", "rootfsPropagation"], mode)

  @doc """
  Set the hostname. Requires the `uts` namespace (on by default).
  """
  @spec hostname(t(), String.t()) :: t()
  def hostname(spec, name) when is_binary(name), do: put(spec, ["hostname"], name)

  @doc """
  Add a mount.

  `mount` is a map with the OCI keys `"destination"`, `"type"`, `"source"`
  and `"options"`. A mount for the same destination replaces the earlier
  one. Mounts are applied in the order they were added.
  """
  @spec mount(t(), map()) :: t()
  def mount(spec, %{"destination" => "/" <> _ = dest} = mount) do
    update(spec, ["mounts"], [], fn mounts ->
      Enum.reject(mounts, &(&1["destination"] == dest)) ++ [mount]
    end)
  end

  def mount(_spec, other),
    do: raise(ArgumentError, "mount needs an absolute \"destination\", got: #{inspect(other)}")

  @doc """
  Bind mount a host path into the container.

  `options` are mount options as strings or atoms. `rbind` is always
  included. Bind mounts are read-write unless `:ro` is given.

      Crunx.Spec.bind(spec, "/data/config", "/etc/app", [:ro, :nosuid])
  """
  @spec bind(t(), String.t(), String.t(), [String.t() | atom()]) :: t()
  def bind(spec, "/" <> _ = source, destination, options \\ []) do
    options = Enum.uniq(["rbind" | Enum.map(options, &to_string/1)])

    mount(spec, %{
      "destination" => destination,
      "type" => "bind",
      "source" => source,
      "options" => options
    })
  end

  @doc """
  Mount a tmpfs.

  Options:

    * `:size` - size in bytes or a string like `"16m"`
    * `:mode` - permissions as a string like `"1777"`
    * `:options` - additional mount options. Defaults to
      `["nosuid", "nodev"]`.
  """
  @spec tmpfs(t(), String.t(), keyword()) :: t()
  def tmpfs(spec, destination, opts \\ []) do
    options =
      Enum.map(Keyword.get(opts, :options, ["nosuid", "nodev"]), &to_string/1) ++
        for {k, v} <- Keyword.take(opts, [:size, :mode]), do: "#{k}=#{v}"

    mount(spec, %{
      "destination" => destination,
      "type" => "tmpfs",
      "source" => "tmpfs",
      "options" => options
    })
  end

  @doc "Remove the mount at `destination`."
  @spec unmount(t(), String.t()) :: t()
  def unmount(spec, destination) do
    update(spec, ["mounts"], [], &Enum.reject(&1, fn m -> m["destination"] == destination end))
  end

  @doc """
  Add the `/dev/mqueue` mount. Requires `CONFIG_POSIX_MQUEUE`.
  """
  @spec mqueue_mount(t()) :: t()
  def mqueue_mount(spec) do
    mount(spec, %{
      "destination" => "/dev/mqueue",
      "type" => "mqueue",
      "source" => "mqueue",
      "options" => ["nosuid", "noexec", "nodev"]
    })
  end

  @doc """
  Add a read-only `/sys/fs/cgroup` mount and a cgroup namespace so the
  container sees its own cgroup as the root. Requires cgroup v2 on the host.
  """
  @spec cgroup_mount(t()) :: t()
  def cgroup_mount(spec) do
    spec
    |> namespace(:cgroup)
    |> mount(%{
      "destination" => "/sys/fs/cgroup",
      "type" => "cgroup",
      "source" => "cgroup",
      "options" => ["nosuid", "noexec", "nodev", "relatime", "ro"]
    })
  end

  @doc "Replace the list of paths that are masked (made unreadable) in the container."
  @spec masked_paths(t(), [String.t()]) :: t()
  def masked_paths(spec, paths) when is_list(paths),
    do: put(spec, ["linux", "maskedPaths"], paths)

  @doc "Replace the list of paths that are remounted read-only in the container."
  @spec readonly_paths(t(), [String.t()]) :: t()
  def readonly_paths(spec, paths) when is_list(paths),
    do: put(spec, ["linux", "readonlyPaths"], paths)

  ## Namespaces

  @doc """
  Add a namespace or change how the container gets it.

  With no `path`, crun creates a new namespace of that type. With a `path`
  (for example `"/var/run/netns/blue"` or `"/proc/1234/ns/net"`) the
  container joins the existing namespace. Joining a network namespace that
  something else set up is the main hook for container networking.
  """
  @spec namespace(t(), namespace(), String.t() | nil) :: t()
  def namespace(spec, type, path \\ nil) do
    name = namespace_name(type)
    ns = put_opt(%{"type" => name}, "path", path)

    update(spec, ["linux", "namespaces"], [], fn list ->
      Enum.reject(list, &(&1["type"] == name)) ++ [ns]
    end)
  end

  @doc """
  Remove a namespace so the container shares it with the host.

  `share_namespace(spec, :network)` gives the container the host's network.
  """
  @spec share_namespace(t(), namespace()) :: t()
  def share_namespace(spec, type) do
    name = namespace_name(type)
    update(spec, ["linux", "namespaces"], [], &Enum.reject(&1, fn ns -> ns["type"] == name end))
  end

  @doc "Return the namespace types the container gets, as atoms."
  @spec namespaces(t()) :: [namespace()]
  def namespaces(spec) do
    by_name = Map.new(@namespace_names, fn {k, v} -> {v, k} end)
    for %{"type" => type} <- get(spec, ["linux", "namespaces"], []), do: Map.fetch!(by_name, type)
  end

  defp namespace_name(type) do
    Map.get(@namespace_names, type) ||
      raise ArgumentError, "unknown namespace #{inspect(type)}"
  end

  @doc """
  Set user namespace ID mappings. Adds the `user` namespace if needed.

  Each mapping is `{container_id, host_id, size}`.
  """
  @spec id_mappings(t(), [{integer(), integer(), integer()}], [{integer(), integer(), integer()}]) ::
          t()
  def id_mappings(spec, uid_mappings, gid_mappings) do
    to_map = fn {c, h, s} -> %{"containerID" => c, "hostID" => h, "size" => s} end

    spec = if :user in namespaces(spec), do: spec, else: namespace(spec, :user)

    spec
    |> put(["linux", "uidMappings"], Enum.map(uid_mappings, to_map))
    |> put(["linux", "gidMappings"], Enum.map(gid_mappings, to_map))
  end

  @doc "Set a sysctl inside the container, e.g. `\"net.ipv4.ip_forward\"`."
  @spec sysctl(t(), String.t(), String.t() | integer()) :: t()
  def sysctl(spec, key, value), do: put(spec, ["linux", "sysctl", key], to_string(value))

  ## Devices

  @doc """
  Create a device node in the container and allow access to it.

  `type` is `"c"` (character) or `"b"` (block).

  Options:

    * `:file_mode` - defaults to `0o660`
    * `:uid`, `:gid` - owner. Defaults to 0.
    * `:access` - cgroup device access. Defaults to `"rwm"`.

  The device cgroup rule is only enforced when crun manages the cgroup
  (`cgroup: :crun`) and the kernel has `CONFIG_CGROUP_BPF`.
  """
  @spec device(t(), String.t(), String.t(), integer(), integer(), keyword()) :: t()
  def device(spec, "/" <> _ = path, type, major, minor, opts \\ []) when type in ["c", "b"] do
    node = %{
      "path" => path,
      "type" => type,
      "major" => major,
      "minor" => minor,
      "fileMode" => Keyword.get(opts, :file_mode, 0o660),
      "uid" => Keyword.get(opts, :uid, 0),
      "gid" => Keyword.get(opts, :gid, 0)
    }

    rule = %{
      "allow" => true,
      "type" => type,
      "major" => major,
      "minor" => minor,
      "access" => Keyword.get(opts, :access, "rwm")
    }

    spec
    |> update(
      ["linux", "devices"],
      [],
      &(Enum.reject(&1, fn d -> d["path"] == path end) ++ [node])
    )
    |> update(["linux", "resources", "devices"], [], &(&1 ++ [rule]))
  end

  ## Cgroups

  @doc """
  Set `linux.resources`, the OCI resource limits.

  crun only applies these when it manages the container's cgroup. With
  `Crunx.Container` that means `cgroup: :crun`. In the default `:muontrap`
  mode use the container's `:limits` option instead.

      Crunx.Spec.resources(spec, %{"memory" => %{"limit" => 64 * 1024 * 1024}, "pids" => %{"limit" => 100}})
  """
  @spec resources(t(), map()) :: t()
  def resources(spec, resources) when is_map(resources) do
    update(spec, ["linux", "resources"], %{}, &deep_merge(&1, stringify(resources)))
  end

  @doc "Set `linux.cgroupsPath`."
  @spec cgroups_path(t(), String.t()) :: t()
  def cgroups_path(spec, path) when is_binary(path), do: put(spec, ["linux", "cgroupsPath"], path)

  ## Seccomp

  @doc """
  Set the seccomp profile.

  `profile` is the OCI `linux.seccomp` object: a map with `"defaultAction"`,
  `"architectures"`, `"syscalls"` and so on. Crunx doesn't generate
  profiles. Bring your own, for example by decoding one from disk with
  `seccomp_file/2`. Pass `nil` to remove the profile.

  Requires `CONFIG_SECCOMP_FILTER`.
  """
  @spec seccomp(t(), map() | nil) :: t()
  def seccomp(spec, nil), do: delete(spec, ["linux", "seccomp"])

  def seccomp(spec, %{} = profile) do
    profile = stringify(profile)

    if !is_binary(profile["defaultAction"]) do
      raise ArgumentError, "a seccomp profile needs a \"defaultAction\""
    end

    put(spec, ["linux", "seccomp"], profile)
  end

  @doc """
  Load an OCI seccomp profile from a JSON file and set it. See `seccomp/2`.
  """
  @spec seccomp_file(t(), Path.t()) :: t()
  def seccomp_file(spec, path), do: seccomp(spec, path |> File.read!() |> JSON.decode!())

  ## Hooks

  @doc """
  Add a lifecycle hook.

  crun runs the program at `path` at the given stage and writes the
  container state JSON (including the container's pid) to its stdin. The
  `:create_runtime` and `:poststop` hooks run in the host's namespaces and
  are where network interfaces usually get created, moved into the
  container's network namespace and torn down again.

  Options: `:args` (including `argv[0]`), `:env` (list of `"K=V"`) and
  `:timeout` in seconds.
  """
  @spec hook(t(), hook_stage(), String.t(), keyword()) :: t()
  def hook(spec, stage, "/" <> _ = path, opts \\ []) do
    name = Map.get(@hook_names, stage) || raise ArgumentError, "unknown hook #{inspect(stage)}"

    hook =
      %{"path" => path}
      |> put_opt("args", opts[:args])
      |> put_opt("env", opts[:env])
      |> put_opt("timeout", opts[:timeout])

    update(spec, ["hooks", name], [], &(&1 ++ [hook]))
  end

  ## Annotations

  @doc "Set an annotation."
  @spec annotation(t(), String.t(), String.t()) :: t()
  def annotation(spec, key, value) when is_binary(key),
    do: put(spec, ["annotations", key], to_string(value))

  ## Generic access

  @doc """
  Put `value` at `path`, a list of keys, creating intermediate maps.

      Crunx.Spec.put(spec, ["linux", "intelRdt", "closID"], "guaranteed")
  """
  @spec put(t(), [String.t()], term()) :: t()
  def put(spec, [key], value), do: Map.put(spec, key, value)

  def put(spec, [key | rest], value) do
    Map.put(spec, key, put(child_map(spec, key), rest, value))
  end

  @doc "Get the value at `path`, a list of keys."
  @spec get(t(), [String.t()], term()) :: term()
  def get(spec, path, default \\ nil) do
    case get_in(spec, path) do
      nil -> default
      value -> value
    end
  end

  @doc "Update the value at `path`, using `default` when nothing is there yet."
  @spec update(t(), [String.t()], term(), (term() -> term())) :: t()
  def update(spec, path, default, fun), do: put(spec, path, fun.(get(spec, path, default)))

  @doc "Delete the value at `path`."
  @spec delete(t(), [String.t()]) :: t()
  def delete(spec, [key]), do: Map.delete(spec, key)

  def delete(spec, [key | rest]) do
    case spec do
      %{^key => %{} = child} -> Map.put(spec, key, delete(child, rest))
      _ -> spec
    end
  end

  defp child_map(spec, key) do
    case Map.get(spec, key) do
      %{} = map -> map
      nil -> %{}
      other -> raise ArgumentError, "can't descend into #{inspect(key)}: #{inspect(other)}"
    end
  end

  @doc """
  Deep merge `overrides` into the spec. Maps merge recursively, everything
  else (lists included) is replaced. Atom keys are converted to strings.
  """
  @spec merge(t(), map()) :: t()
  def merge(spec, overrides) when is_map(overrides), do: deep_merge(spec, stringify(overrides))

  defp deep_merge(%{} = a, %{} = b), do: Map.merge(a, b, fn _k, x, y -> deep_merge(x, y) end)
  defp deep_merge(_a, b), do: b

  defp stringify(%{} = map), do: Map.new(map, fn {k, v} -> {to_string(k), stringify(v)} end)
  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(other), do: other

  ## Encoding

  @doc "Encode the spec as JSON."
  @spec to_json(t()) :: String.t()
  def to_json(spec), do: spec |> JSON.encode_to_iodata!() |> IO.iodata_to_binary()

  @doc "Decode a spec from JSON."
  @spec from_json(String.t()) :: {:ok, t()} | {:error, term()}
  def from_json(json) do
    case JSON.decode(json) do
      {:ok, %{} = spec} -> {:ok, spec}
      {:ok, other} -> {:error, {:not_an_object, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Read a `config.json`."
  @spec read(Path.t()) :: {:ok, t()} | {:error, term()}
  def read(path) do
    with {:ok, json} <- File.read(path), do: from_json(json)
  end

  @doc """
  Check the things crun would reject anyway, but with a friendlier error.

  Returns `:ok` or `{:error, [message]}`. This is not a schema validation.
  """
  @spec validate(t()) :: :ok | {:error, [String.t()]}
  def validate(spec) when is_map(spec) do
    errors =
      [
        check(is_binary(spec["ociVersion"]), "ociVersion is missing"),
        check(is_binary(get(spec, ["root", "path"])), "root.path is missing"),
        check(
          valid_args?(get(spec, ["process", "args"])),
          "process.args must be a non-empty list of strings"
        ),
        check(
          match?("/" <> _, get(spec, ["process", "cwd"], "/")),
          "process.cwd must be absolute"
        ),
        check(
          get(spec, ["hostname"]) == nil or "uts" in namespace_types(spec),
          "hostname requires the uts namespace"
        ),
        check(
          get(spec, ["linux", "uidMappings"]) == nil or "user" in namespace_types(spec),
          "uidMappings requires the user namespace"
        ),
        check(
          Enum.all?(get(spec, ["mounts"], []), &match?(%{"destination" => "/" <> _}, &1)),
          "every mount needs an absolute destination"
        )
      ]
      |> Enum.reject(&is_nil/1)

    if errors == [], do: :ok, else: {:error, errors}
  end

  defp namespace_types(spec),
    do: for(%{"type" => t} <- get(spec, ["linux", "namespaces"], []), do: t)

  defp valid_args?([_ | _] = args), do: Enum.all?(args, &is_binary/1)
  defp valid_args?(_), do: false

  defp check(true, _message), do: nil
  defp check(false, message), do: message

  defp put_opt(map, _key, nil), do: map
  defp put_opt(map, key, value), do: Map.put(map, key, value)

  defp string!(value, what) do
    if !is_binary(value) or String.contains?(value, "\0") do
      raise ArgumentError, "invalid #{what}: #{inspect(value)}"
    end
  end
end
