defmodule Crunx do
  @moduledoc """
  Run OCI containers from Elixir with [crun](https://github.com/containers/crun).

  Crunx ships a static `crun` and runs containers as supervised processes
  through MuonTrap ports. It covers the container runtime and nothing
  above it: you bring a root filesystem directory and say what to run.

      spec = Crunx.Spec.new(args: ["/bin/echo", "hello"])

      # Run to completion
      {:ok, {"hello\\n", 0}} = Crunx.run(spec, rootfs: "/data/rootfs/alpine")

      # Or keep it running, supervised by the :crunx application
      {:ok, _pid} = Crunx.start_container(id: "web", spec: spec, rootfs: "/data/rootfs/alpine")
      {"...", 0} = Crunx.exec("web", ["ps"])
      {:ok, 143} = Crunx.stop_container("web")

  The pieces:

    * `Crunx.Spec` builds the OCI configuration
    * `Crunx.Container` is the process that owns a running container. Put
      it in your own supervision tree, or let `start_container/1` do it.
    * `Crunx.Rootfs` and `Crunx.Network` are the behaviours to implement for
      image handling and networking
    * `Crunx.Runtime` is the direct interface to the crun command line
    * `Crunx.Requirements` tells you what the kernel you're on is missing

  Functions here that take a `container` accept the ID given at start or the
  pid of the `Crunx.Container`.
  """

  alias Crunx.{Container, Launch, Runtime}

  @type container() :: String.t() | pid()

  @doc """
  Run a container to completion and return its output and exit status.

  The container runs in the calling process, like `System.cmd/3`. If the
  caller dies, the container is killed.

  Takes the `Crunx.Container` options `:id`, `:rootfs`, `:network`,
  `:cgroup`, `:limits`, `:run` and `:runtime`, and:

    * `:timeout` - milliseconds after which the container is killed. The
      status is then `:timeout`.
    * `:into` - a `Collectable` for the output. Defaults to `""`.
    * `:stderr_to_stdout` - defaults to `true`

  Returns `{:error, reason}` if the container couldn't be set up. A crun
  failure, such as a command that doesn't exist in the root filesystem, is a
  non-zero status with crun's message in the output.
  """
  @spec run(Crunx.Spec.t(), keyword()) ::
          {:ok, {Collectable.t(), non_neg_integer() | :timeout}} | {:error, term()}
  def run(spec, opts \\ []) do
    {cmd_opts, opts} = Keyword.split(opts, [:timeout, :into, :stderr_to_stdout])
    cmd_opts = Keyword.put_new(cmd_opts, :stderr_to_stdout, true)

    with {:ok, launch} <- Launch.prepare(Keyword.put(opts, :spec, spec)) do
      try do
        {:ok, MuonTrap.cmd(launch.runtime.crun, launch.args, cmd_opts ++ launch.muontrap_opts)}
      after
        Launch.cleanup(launch)
      end
    end
  end

  @doc """
  Start a container under Crunx's own supervisor.

  Takes the `Crunx.Container` options plus `:restart` (`:temporary` by
  default, so a container that exits is not started again).
  """
  @spec start_container(keyword()) :: DynamicSupervisor.on_start_child()
  def start_container(opts) do
    opts = Keyword.put_new(opts, :restart, :temporary)
    DynamicSupervisor.start_child(Crunx.ContainerSupervisor, Container.child_spec(opts))
  end

  @doc """
  Stop a container gracefully. See `Crunx.Container.stop/2`.

  Returns `{:ok, exit_status}`, or `{:error, :not_found}` if there is no
  such container.
  """
  @spec stop_container(container(), keyword()) :: {:ok, non_neg_integer()} | {:error, :not_found}
  def stop_container(container, opts \\ []) do
    with {:ok, pid} <- fetch(container) do
      case Container.stop(pid, opts) do
        {:error, :not_running} -> {:error, :not_found}
        result -> result
      end
    end
  end

  @doc "Run a command in a container. See `Crunx.Container.exec/3`."
  @spec exec(container(), [String.t()], keyword()) ::
          {Collectable.t(), non_neg_integer() | :timeout}
  def exec(container, command, opts \\ []), do: Container.exec(fetch!(container), command, opts)

  @doc "Send a signal to a container's main process. See `Crunx.Container.kill/2`."
  @spec kill(container(), String.t() | atom() | pos_integer()) :: :ok | {:error, term()}
  def kill(container, signal \\ "SIGKILL") do
    with {:ok, pid} <- fetch(container), do: Container.kill(pid, signal)
  end

  @doc "Return the OCI state of a container. See `Crunx.Container.state/1`."
  @spec state(container()) :: {:ok, map()} | {:error, term()}
  def state(container) do
    with {:ok, pid} <- fetch(container), do: Container.state(pid)
  end

  @doc """
  The running containers as `{id, pid}`, sorted by ID.
  """
  @spec list() :: [{String.t(), pid()}]
  def list() do
    Crunx.Registry
    |> Registry.select([{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.sort()
  end

  @doc "The pid of the `Crunx.Container` with the given ID, or `nil`."
  @spec whereis(String.t()) :: pid() | nil
  def whereis(id) when is_binary(id) do
    case Registry.lookup(Crunx.Registry, id) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  @doc """
  A `:via` tuple for addressing a container by ID with the
  `Crunx.Container` functions.
  """
  @spec via(String.t()) :: {:via, Registry, {Crunx.Registry, String.t()}}
  def via(id) when is_binary(id), do: {:via, Registry, {Crunx.Registry, id}}

  @doc "The version of the crun in use, e.g. `\"1.31\"`."
  @spec crun_version() :: {:ok, String.t()} | {:error, Crunx.Error.t()}
  def crun_version(), do: Runtime.version(Runtime.new())

  defp fetch(pid) when is_pid(pid), do: {:ok, pid}

  defp fetch(id) when is_binary(id) do
    case whereis(id) do
      nil -> {:error, :not_found}
      pid -> {:ok, pid}
    end
  end

  defp fetch!(container) do
    case fetch(container) do
      {:ok, pid} -> pid
      {:error, :not_found} -> raise ArgumentError, "no container #{inspect(container)}"
    end
  end
end
