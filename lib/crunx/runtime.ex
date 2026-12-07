defmodule Crunx.Runtime do
  @moduledoc """
  A thin wrapper over the `crun` command line.

  This is the low-level interface: every function runs one `crun` command to
  completion through `MuonTrap.cmd/3` and returns its result. Nothing here
  keeps a process around. For running containers that are supervised and
  cleaned up, use `Crunx.Container` which builds on this module.

  The crun CLI is the [OCI runtime command line
  interface](https://github.com/opencontainers/runtime-tools/blob/master/docs/command-line-interface.md),
  which is the stable way to drive crun. (libcrun, the C library, explicitly
  has no API stability.)

  ## Configuration

  All functions take a `t:t/0` made with `new/1`. Defaults come from the
  application environment:

      config :crunx,
        crun_path: "/usr/bin/crun",   # default: the bundled static crun
        state_dir: "/run/crunx",      # default: /run/crunx, or under the tmp dir when not root
        log_level: :error             # crun's own log level: :error | :warning | :debug
  """

  alias Crunx.Error

  defstruct [:crun, :state_dir, :root, log_level: :error, cgroup_manager: :cgroupfs]

  @typedoc """
    * `:crun` - path to the crun executable
    * `:state_dir` - directory Crunx owns. crun's state lives in `root`
      below it and generated bundles in `bundles`.
    * `:root` - crun's `--root`: where it tracks containers
    * `:log_level` - `:error`, `:warning` or `:debug`
    * `:cgroup_manager` - `:cgroupfs` (crun creates and configures the
      container's cgroup) or `:disabled` (the container stays in the cgroup of
      whoever started crun)
  """
  @type t() :: %__MODULE__{
          crun: Path.t(),
          state_dir: Path.t(),
          root: Path.t(),
          log_level: :error | :warning | :debug,
          cgroup_manager: :cgroupfs | :disabled
        }

  @type id() :: String.t()
  @type result(value) :: {:ok, value} | {:error, Error.t()}

  @doc """
  Build a runtime configuration.

  Options override the application environment: `:crun_path`, `:state_dir`,
  `:log_level` and `:cgroup_manager`.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    state_dir = opts[:state_dir] || Application.get_env(:crunx, :state_dir) || default_state_dir()

    log_level = opts[:log_level] || Application.get_env(:crunx, :log_level, :error)
    cgroup_manager = Keyword.get(opts, :cgroup_manager, :cgroupfs)

    if log_level not in [:error, :warning, :debug] do
      raise ArgumentError, "invalid :log_level #{inspect(log_level)}"
    end

    if cgroup_manager not in [:cgroupfs, :disabled] do
      raise ArgumentError, "invalid :cgroup_manager #{inspect(cgroup_manager)}"
    end

    %__MODULE__{
      crun: opts[:crun_path] || executable(),
      state_dir: state_dir,
      root: Path.join(state_dir, "root"),
      log_level: log_level,
      cgroup_manager: cgroup_manager
    }
  end

  @doc """
  Path to the crun executable: the `:crun_path` application environment if
  set, otherwise the static crun shipped in this library's `priv` directory.
  """
  @spec executable() :: Path.t()
  def executable() do
    Application.get_env(:crunx, :crun_path) || Application.app_dir(:crunx, ["priv", "crun"])
  end

  @doc false
  @spec default_state_dir() :: Path.t()
  def default_state_dir() do
    if File.dir?("/run") and writable?("/run") do
      "/run/crunx"
    else
      Path.join(System.tmp_dir!(), "crunx-#{System.get_env("USER", "user")}")
    end
  end

  defp writable?(dir) do
    match?({:ok, %File.Stat{access: access}} when access in [:write, :read_write], File.stat(dir))
  end

  @doc "Where generated bundles for this runtime live."
  @spec bundles_dir(t()) :: Path.t()
  def bundles_dir(%__MODULE__{state_dir: dir}), do: Path.join(dir, "bundles")

  @doc """
  The arguments that go before the crun subcommand.
  """
  @spec global_args(t()) :: [String.t()]
  def global_args(%__MODULE__{} = rt) do
    [
      "--root",
      rt.root,
      "--log-level",
      Atom.to_string(rt.log_level),
      "--cgroup-manager",
      Atom.to_string(rt.cgroup_manager)
    ]
  end

  @doc """
  The full argument list for `crun run` in the foreground.

  This is what `Crunx.Container` hands to MuonTrap. Options:

    * `:no_pivot` - don't `pivot_root`. Needed when the host's root
      filesystem is an initramfs.
    * `:keep` - don't delete the container state when it exits
    * `:pid_file` - write the container's host pid to this file
    * `:config` - config file name if it isn't `config.json`
    * `:no_new_keyring` - keep the session keyring
  """
  @spec run_args(t(), id(), Path.t(), keyword()) :: [String.t()]
  def run_args(%__MODULE__{} = rt, id, bundle, opts \\ []) do
    validate_id!(id)
    global_args(rt) ++ ["run", "--bundle", bundle] ++ create_flags(opts) ++ [id]
  end

  defp create_flags(opts) do
    Enum.flat_map(opts, fn
      {:no_pivot, true} -> ["--no-pivot"]
      {:keep, true} -> ["--keep"]
      {:no_new_keyring, true} -> ["--no-new-keyring"]
      {:pid_file, path} when is_binary(path) -> ["--pid-file", path]
      {:config, path} when is_binary(path) -> ["--config", path]
      {_key, falsy} when falsy in [false, nil] -> []
      other -> raise ArgumentError, "invalid option #{inspect(other)}"
    end)
  end

  @doc "Return crun's version, e.g. `\"1.31\"`."
  @spec version(t()) :: result(String.t())
  def version(%__MODULE__{} = rt) do
    with {:ok, out} <- cmd(rt, ["--version"], global: false) do
      case Regex.run(~r/crun version (\S+)/, out) do
        [_, version] -> {:ok, version}
        _ -> {:error, %Error{command: "--version", status: 0, message: out}}
      end
    end
  end

  @doc """
  Return what this crun build and kernel support (`crun features`) as a
  decoded map: namespaces, capabilities, seccomp actions, mount options...
  """
  @spec features(t()) :: result(map())
  def features(%__MODULE__{} = rt), do: json_cmd(rt, ["features"])

  @doc """
  Create a container without starting its process (`crun create`).

  The container's init is set up and then blocks until `start/2`. This
  two-step flow is for callers that need to do something between namespace
  creation and the workload starting.

  Since nothing is attached to the container afterwards, its stdio goes to
  the file given by `:output` (default `/dev/null`). Nothing supervises a
  container made this way: you're responsible for `kill/4` and `delete/3`.
  `Crunx.Container` is almost always the better choice.

  Options: `:output` and everything `run_args/4` accepts.
  """
  @spec create(t(), id(), Path.t(), keyword()) :: result(:ok)
  def create(%__MODULE__{} = rt, id, bundle, opts \\ []) do
    validate_id!(id)
    {output, opts} = Keyword.pop(opts, :output, "/dev/null")
    File.mkdir_p!(rt.root)

    # crun's own errors would follow the container's stdio, so they get a
    # log file of their own.
    log = Path.join(rt.state_dir, "create-#{id}-#{System.unique_integer([:positive])}.log")

    args =
      global_args(rt) ++
        ["--log", "file:" <> log, "create", "--bundle", bundle] ++ create_flags(opts) ++ [id]

    # crun hands its own stdio to the container. Detach it from the pipes
    # that go back to the BEAM, or the container would hold them open.
    script = ~s(out="$1"; shift; exec "$@" </dev/null >>"$out" 2>&1)

    try do
      case MuonTrap.cmd("/bin/sh", ["-c", script, "sh", output, rt.crun | args],
             stderr_to_stdout: true
           ) do
        {_, 0} ->
          {:ok, :ok}

        {out, status} ->
          message =
            case File.read(log) do
              {:ok, data} when data != "" -> data
              _ -> out
            end

          {:error, error("create", status, message)}
      end
    after
      File.rm(log)
    end
  end

  @doc "Start the process of a created container (`crun start`)."
  @spec start(t(), id()) :: result(:ok)
  def start(%__MODULE__{} = rt, id), do: ok_cmd(rt, id, ["start", id])

  @doc """
  Return the OCI state of a container (`crun state`).

  The map has the keys `"id"`, `"status"` (`"created"`, `"running"`,
  `"paused"` or `"stopped"`), `"pid"`, `"bundle"`, `"rootfs"` and
  `"annotations"`.
  """
  @spec state(t(), id()) :: result(map())
  def state(%__MODULE__{} = rt, id), do: json_cmd(rt, ["state", validate_id!(id)])

  @doc """
  List the containers crun knows about in this runtime's root.

  Each entry is a map with `"id"`, `"pid"`, `"status"`, `"bundle"`,
  `"created"` and `"owner"`.
  """
  @spec list(t()) :: result([map()])
  def list(%__MODULE__{} = rt) do
    if File.dir?(rt.root) do
      with {:ok, list} <- json_cmd(rt, ["list", "--format", "json"]), do: {:ok, list || []}
    else
      {:ok, []}
    end
  end

  @doc """
  Send a signal to the container's init process (`crun kill`).

  `signal` is a name like `"SIGTERM"` or `"TERM"`, an atom like `:sigterm`
  or a number. With `all: true` every process in the container is signalled,
  which needs a cgroup managed by crun.
  """
  @spec kill(t(), id(), String.t() | atom() | pos_integer(), keyword()) :: result(:ok)
  def kill(%__MODULE__{} = rt, id, signal \\ "SIGTERM", opts \\ []) do
    all = if opts[:all], do: ["--all"], else: []
    ok_cmd(rt, id, ["kill"] ++ all ++ [id, signal_name(signal)])
  end

  @doc false
  @spec signal_name(String.t() | atom() | pos_integer()) :: String.t()
  def signal_name(signal) when is_integer(signal) and signal > 0, do: Integer.to_string(signal)
  def signal_name(signal) when is_atom(signal), do: signal |> Atom.to_string() |> signal_name()

  def signal_name(signal) when is_binary(signal) do
    name = String.upcase(signal)

    cond do
      name =~ ~r/\A[1-9]\d*\z/ -> name
      name =~ ~r/\ASIG[A-Z][A-Z0-9]*([+-]\d+)?\z/ -> name
      name =~ ~r/\A[A-Z][A-Z0-9]*([+-]\d+)?\z/ -> "SIG" <> name
      true -> raise ArgumentError, "invalid signal #{inspect(signal)}"
    end
  end

  @doc """
  Delete a container's state (`crun delete`).

  With `force: true` a running container is killed first. Deleting a
  container that doesn't exist is not an error when forcing.
  """
  @spec delete(t(), id(), keyword()) :: result(:ok)
  def delete(%__MODULE__{} = rt, id, opts \\ []) do
    force = if opts[:force], do: ["--force"], else: []
    ok_cmd(rt, id, ["delete"] ++ force ++ [id])
  end

  @doc """
  Run a command inside a running container (`crun exec`) and wait for it.

  Returns `{output, exit_status}` like `System.cmd/3`. A crun failure, such
  as the container not running, also shows up as a non-zero status with the
  error text in the output.

  Options:

    * `:env` - map or list of `{name, value}` to add to the environment
    * `:cwd` - working directory in the container
    * `:user` - `"uid"` or `"uid:gid"`
    * `:cap` - list of additional capabilities
    * `:no_new_privs` - boolean
    * `:cgroup` - sub-cgroup of the container to run in
    * `:into`, `:timeout`, `:stderr_to_stdout` (default `true`) - as for
      `MuonTrap.cmd/3`
  """
  @spec exec(t(), id(), [String.t()], keyword()) ::
          {Collectable.t(), non_neg_integer() | :timeout}
  def exec(%__MODULE__{} = rt, id, [_ | _] = command, opts \\ []) do
    validate_id!(id)
    {cmd_opts, opts} = Keyword.split(opts, [:into, :timeout, :stderr_to_stdout])
    cmd_opts = Keyword.put_new(cmd_opts, :stderr_to_stdout, true)
    args = global_args(rt) ++ ["exec"] ++ exec_flags(opts) ++ [id | command]
    MuonTrap.cmd(rt.crun, args, cmd_opts)
  end

  defp exec_flags(opts) do
    Enum.flat_map(opts, fn
      {:env, env} -> Enum.flat_map(env, fn {k, v} -> ["--env", "#{k}=#{v}"] end)
      {:cwd, cwd} -> ["--cwd", cwd]
      {:user, user} -> ["--user", to_string(user)]
      {:cap, caps} -> Enum.flat_map(caps, &["--cap", to_string(&1)])
      {:no_new_privs, true} -> ["--no-new-privs"]
      {:no_new_privs, false} -> []
      {:cgroup, path} -> ["--cgroup", path]
      other -> raise ArgumentError, "invalid exec option #{inspect(other)}"
    end)
  end

  @doc "Freeze every process in the container (`crun pause`). Needs a crun-managed cgroup."
  @spec pause(t(), id()) :: result(:ok)
  def pause(%__MODULE__{} = rt, id), do: ok_cmd(rt, id, ["pause", id])

  @doc "Thaw a paused container (`crun resume`)."
  @spec resume(t(), id()) :: result(:ok)
  def resume(%__MODULE__{} = rt, id), do: ok_cmd(rt, id, ["resume", id])

  @doc "List the host pids of the container's processes (`crun ps`). Needs a crun-managed cgroup."
  @spec ps(t(), id()) :: result([pos_integer()])
  def ps(%__MODULE__{} = rt, id), do: json_cmd(rt, ["ps", "--format", "json", validate_id!(id)])

  @doc """
  Change the resource limits of a running container (`crun update`).

  `resources` is an OCI `linux.resources` map. Needs a crun-managed cgroup.
  """
  @spec update(t(), id(), map()) :: result(:ok)
  def update(%__MODULE__{} = rt, id, %{} = resources) do
    File.mkdir_p!(rt.state_dir)
    path = Path.join(rt.state_dir, "update-#{System.unique_integer([:positive])}.json")
    File.write!(path, JSON.encode_to_iodata!(resources))

    try do
      ok_cmd(rt, id, ["update", "--resources", path, id])
    after
      File.rm(path)
    end
  end

  @doc """
  Run an arbitrary crun subcommand and return its combined output.
  """
  @spec cmd(t(), [String.t()], keyword()) :: result(String.t())
  def cmd(%__MODULE__{} = rt, args, opts \\ []) do
    global = if Keyword.get(opts, :global, true), do: global_args(rt), else: []

    case MuonTrap.cmd(rt.crun, global ++ args, stderr_to_stdout: true) do
      {out, 0} -> {:ok, out}
      {out, status} -> {:error, error(Enum.join(args, " "), status, out)}
    end
  rescue
    e in ErlangError ->
      {:error,
       %Error{
         command: Enum.join(args, " "),
         status: nil,
         message: Exception.message(e),
         reason: e.original
       }}
  end

  defp ok_cmd(rt, id, args) do
    validate_id!(id)
    with {:ok, _} <- cmd(rt, args), do: {:ok, :ok}
  end

  defp json_cmd(rt, args) do
    with {:ok, out} <- cmd(rt, args) do
      case JSON.decode(out) do
        {:ok, decoded} -> {:ok, decoded}
        {:error, _} -> {:error, error(Enum.join(args, " "), 0, out)}
      end
    end
  end

  defp error(command, status, output) do
    message = String.trim(output)

    reason =
      cond do
        message =~ ~r/does not exist|No such file or directory|not found/i and
            command =~ ~r/^(state|kill|delete|start|pause|resume|ps|update|exec)/ ->
          :not_found

        message =~ "already exists" ->
          :already_exists

        message =~ ~r/not running|is not created|container not running|No such process/i ->
          :not_running

        true ->
          :crun_failed
      end

    %Error{command: command, status: status, message: message, reason: reason}
  end

  @doc """
  Raise unless `id` is a valid container ID: letters, digits, `_`, `.`, `+`
  and `-`, starting with a letter or digit.
  """
  @spec validate_id!(term()) :: id()
  def validate_id!(id) do
    if is_binary(id) and id =~ ~r/\A[a-zA-Z0-9][a-zA-Z0-9_.+-]*\z/ and byte_size(id) <= 128 do
      id
    else
      raise ArgumentError, "invalid container id #{inspect(id)}"
    end
  end
end
