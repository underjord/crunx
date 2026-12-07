defmodule Crunx.Container do
  @moduledoc """
  A running container as a supervised process.

  Each `Crunx.Container` owns one `crun run` invocation that is held by a
  `MuonTrap.Daemon`. The container lives exactly as long as this process:

    * when the container's main process exits, this process stops
    * when this process stops or crashes, the container is stopped and
      everything it left behind is removed
    * when the whole BEAM dies, MuonTrap's port program notices and kills
      the container

  Put it in a supervision tree like any other worker:

      children = [
        {Crunx.Container,
         id: "web",
         spec: Crunx.Spec.new(args: ["/usr/bin/httpd", "-f"]),
         rootfs: "/data/rootfs/web",
         network: :host,
         limits: %{memory_max: 64 * 1024 * 1024, pids_max: 50},
         output: {:logger, :info}}
      ]

  ## Options

    * `:spec` - (required) the OCI configuration from `Crunx.Spec`
    * `:id` - container ID. Defaults to a random one. Must be unique among
      running containers.
    * `:rootfs` - a directory, or a `{module, arg}` `Crunx.Rootfs` provider.
      Overrides the spec's `root.path`.
    * `:network` - `:host`, `:none`, or a `{module, arg}` `Crunx.Network`
      provider. Without it the spec is used as it is.
    * `:cgroup` - how the container's cgroup is managed. See below. Defaults
      to `:auto`.
    * `:limits` - resource limits in `:muontrap` cgroup mode, as MuonTrap's
      `:cgroup` map: `%{memory_max: bytes, cpu_max: {quota_us, period_us},
      pids_max: n, cpu_weight: 1..10000, ...}`
    * `:output` - where the container's stdout and stderr go, line by line:
      * `nil` - nowhere except the buffer read by `output/1` (default)
      * `{:logger, level}` - to `Logger` with `crunx_id` metadata
      * `{:send, pid}` - `{:crunx, id, {:output, line}}` messages
      * a 1-arity function called with each line
    * `:output_buffer` - how many of the most recent lines to keep for
      `output/1`. Defaults to 100.
    * `:notify` - a pid that gets `{:crunx, id, {:exit, status}}` when the
      container is gone
    * `:stop_signal` - signal for a graceful stop. Defaults to `"SIGTERM"`.
    * `:stop_timeout` - milliseconds to wait after the stop signal before
      the container is killed. Defaults to 10 seconds.
    * `:exit_status_to_reason` - maps the container's exit status to this
      process's exit reason. By default 0 is `:normal` and anything else is
      `{:exit_status, n}`, so a `:transient` child restarts on failure.
    * `:run` - options for `crun run`: `:no_pivot`, `:no_new_keyring`. See
      `Crunx.Runtime.run_args/4`.
    * `:runtime` - a `Crunx.Runtime` or options for `Crunx.Runtime.new/1`
    * `:name` - GenServer name registration

  ## Cgroup modes

    * `:muontrap` - MuonTrap creates a cgroup at `crunx/<id>`, applies
      `:limits` and starts crun inside it with crun's own cgroup handling
      turned off. Every process of the container stays in that cgroup, which
      is what makes cleanup reliable: MuonTrap kills the whole cgroup
      (`cgroup.kill`) on the way out, even if the BEAM was killed. `pause/1`,
      `stats/1` and `pids/1` work.
    * `:crun` - crun creates the cgroup (at `crunx/<id>` unless the spec has
      a `cgroupsPath`) and applies the spec's `linux.resources`. Use this for
      what MuonTrap's limits don't cover, such as device rules or `io.max`.
      Cleanup after a BEAM crash is left to the next boot's reaper.
    * `:none` - no cgroup. No limits, no `pause/1`, no statistics. The
      container is still killed when its init process is, courtesy of the
      PID namespace.
    * `:auto` - `:muontrap` if cgroup v2 is usable, otherwise `:none`

  ## Stopping

  `stop/2`, a supervisor shutdown and any other termination all do the same
  thing: send `:stop_signal`, wait up to `:stop_timeout`, then `SIGKILL`.
  Remember that a container's main process is PID 1 in its PID namespace and
  the kernel doesn't deliver signals to PID 1 that it has no handler for. A
  bare `sleep` ignores `SIGTERM` and takes the full timeout.
  """

  use GenServer

  alias Crunx.{Bundle, Cgroup, Runtime, Spec}

  require Logger

  @type server() :: GenServer.server()
  @type exit_status() :: non_neg_integer()

  @cgroup_base "crunx"
  @kill_grace 5_000

  defstruct [
    :id,
    :runtime,
    :bundle,
    :daemon,
    :cgroup_mode,
    :cgroup_path,
    :output,
    :notify,
    :stop_signal,
    :stop_timeout,
    :exit_status_to_reason,
    :rootfs,
    :network,
    :started_at,
    :exit_status,
    buffer: :queue.new(),
    buffer_size: 0,
    buffer_max: 100,
    paused: false,
    waiters: []
  ]

  ## Client API

  @doc false
  def child_spec(opts) do
    stop_timeout = Keyword.get(opts, :stop_timeout, 10_000)

    %{
      id: {__MODULE__, Keyword.get(opts, :id, :default)},
      start: {__MODULE__, :start_link, [opts]},
      restart: Keyword.get(opts, :restart, :permanent),
      # Enough for the stop signal, the kill and the cleanup
      shutdown: stop_timeout + 2 * @kill_grace + 5_000
    }
  end

  @doc """
  Start a container. See the module documentation for the options.

  Returns once `crun run` has been launched. That's before the container's
  process is necessarily running. Use `await_running/2` to wait for that. If
  crun fails to start the container, this process exits shortly afterwards
  with crun's exit status and its error message in `output/1`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {gen_opts, opts} = Keyword.split(opts, [:name])
    opts = Keyword.delete(opts, :restart)
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "Like `start_link/1` without the link."
  @spec start(keyword()) :: GenServer.on_start()
  def start(opts) do
    {gen_opts, opts} = Keyword.split(opts, [:name])
    opts = Keyword.delete(opts, :restart)
    GenServer.start(__MODULE__, opts, gen_opts)
  end

  @doc """
  Stop the container gracefully and wait until it's gone.

  Returns `{:ok, exit_status}`. A process killed by a signal has an exit
  status of 128 plus the signal number. The container process exits with
  reason `:normal` afterwards.

  Options: `:signal` and `:timeout` override `:stop_signal` and
  `:stop_timeout`.
  """
  @spec stop(server(), keyword()) :: {:ok, exit_status()}
  def stop(server, opts \\ []) do
    timeout = if t = opts[:timeout], do: t + 2 * @kill_grace + 5_000, else: :infinity
    GenServer.call(server, {:stop, opts}, timeout)
  catch
    :exit, {reason, _} when reason in [:noproc, :normal] -> {:error, :not_running}
  end

  @doc """
  Send a signal to the container's main process.
  """
  @spec kill(server(), String.t() | atom() | pos_integer()) :: :ok | {:error, Crunx.Error.t()}
  def kill(server, signal \\ "SIGKILL") do
    {rt, id} = handle(server)
    with {:ok, :ok} <- Runtime.kill(rt, id, signal), do: :ok
  end

  @doc """
  Run a command in the container and wait for it to finish.

  Returns `{output, exit_status}` like `System.cmd/3`. See
  `Crunx.Runtime.exec/4` for the options. The command runs in the calling
  process, so many can run at once.
  """
  @spec exec(server(), [String.t()], keyword()) :: {Collectable.t(), exit_status() | :timeout}
  def exec(server, command, opts \\ []) do
    {rt, id} = handle(server)
    Runtime.exec(rt, id, command, opts)
  end

  @doc """
  Return the OCI state of the container: a map with `"status"`
  (`"created"`, `"running"`, `"paused"` or `"stopped"`), `"pid"` and more.
  """
  @spec state(server()) :: {:ok, map()} | {:error, Crunx.Error.t()}
  def state(server) do
    {rt, id} = handle(server)
    Runtime.state(rt, id)
  end

  @doc """
  Wait until the container's process is running.

  Returns `{:ok, os_pid}` with the host pid of the container's init process,
  or `{:error, :timeout}`. Exits if the container process dies first.
  """
  @spec await_running(server(), timeout()) :: {:ok, pos_integer()} | {:error, :timeout}
  def await_running(server, timeout \\ 5_000) do
    {rt, id} = handle(server)
    deadline = System.monotonic_time(:millisecond) + timeout
    poll_running(server, rt, id, deadline)
  end

  defp poll_running(server, rt, id, deadline) do
    case Runtime.state(rt, id) do
      {:ok, %{"status" => status, "pid" => pid}} when status in ["running", "paused"] ->
        {:ok, pid}

      _ ->
        cond do
          System.monotonic_time(:millisecond) >= deadline ->
            {:error, :timeout}

          not alive?(server) ->
            exit({:noproc, {__MODULE__, :await_running, [server]}})

          true ->
            Process.sleep(25)
            poll_running(server, rt, id, deadline)
        end
    end
  end

  defp alive?(server) do
    case GenServer.whereis(server) do
      pid when is_pid(pid) -> Process.alive?(pid)
      _ -> false
    end
  end

  @doc """
  Wait for the container to exit by itself and return `{:ok, exit_status}`.

  Returns `{:error, :timeout}` if it's still running after `timeout`.
  """
  @spec await_exit(server(), timeout()) :: {:ok, exit_status()} | {:error, :timeout}
  def await_exit(server, timeout \\ :infinity) do
    case GenServer.whereis(server) do
      nil ->
        exit({:noproc, {__MODULE__, :await_exit, [server, timeout]}})

      pid ->
        ref = Process.monitor(pid)
        GenServer.cast(pid, {:await_exit, self(), ref})

        receive do
          {:crunx_exit, ^ref, status} ->
            Process.demonitor(ref, [:flush])
            {:ok, status}

          {:DOWN, ^ref, _, _, reason} ->
            exit({reason, {__MODULE__, :await_exit, [server, timeout]}})
        after
          timeout ->
            Process.demonitor(ref, [:flush])
            {:error, :timeout}
        end
    end
  end

  @doc """
  Return information about the container process.

  A map with `:id`, `:bundle`, `:cgroup_mode`, `:cgroup_path`, `:paused`,
  `:started_at` and `:runtime`.
  """
  @spec info(server()) :: map()
  def info(server), do: GenServer.call(server, :info)

  @doc "The most recent output lines, oldest first. See the `:output_buffer` option."
  @spec output(server()) :: [String.t()]
  def output(server), do: GenServer.call(server, :output)

  @doc """
  Freeze every process in the container. Needs a cgroup.
  """
  @spec pause(server()) :: :ok | {:error, term()}
  def pause(server), do: GenServer.call(server, {:freeze, true})

  @doc "Thaw a paused container."
  @spec resume(server()) :: :ok | {:error, term()}
  def resume(server), do: GenServer.call(server, {:freeze, false})

  @doc """
  Host pids of all processes in the container. Needs a cgroup.

  In `:muontrap` cgroup mode this includes the `crun` process that waits on
  the container.
  """
  @spec pids(server()) :: {:ok, [pos_integer()]} | {:error, term()}
  def pids(server), do: GenServer.call(server, :pids)

  @doc """
  Resource usage from the container's cgroup.

  A map keyed by cgroup v2 file name, e.g. `"memory.current"`,
  `"pids.current"` and `"cpu.stat"`. See `Crunx.Cgroup.stats/1`.
  """
  @spec stats(server()) :: {:ok, map()} | {:error, term()}
  def stats(server), do: GenServer.call(server, :stats)

  @doc """
  Change resource limits while the container runs.

  In `:muontrap` cgroup mode `limits` is a map like the `:limits` option. In
  `:crun` mode it is an OCI `linux.resources` map.
  """
  @spec update(server(), map()) :: :ok | {:error, term()}
  def update(server, %{} = limits), do: GenServer.call(server, {:update, limits})

  defp handle(server), do: GenServer.call(server, :handle)

  ## Server

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)

    id = Runtime.validate_id!(Keyword.get_lazy(opts, :id, &random_id/0))
    spec = Keyword.get(opts, :spec) || raise ArgumentError, "the :spec option is required"
    cgroup_mode = resolve_cgroup_mode(Keyword.get(opts, :cgroup, :auto))
    runtime = runtime(Keyword.get(opts, :runtime, []), cgroup_mode)

    state = %__MODULE__{
      id: id,
      runtime: runtime,
      bundle: Path.join(Runtime.bundles_dir(runtime), id),
      cgroup_mode: cgroup_mode,
      cgroup_path: cgroup_path(cgroup_mode, id, spec),
      output: validate_output!(Keyword.get(opts, :output)),
      notify: Keyword.get(opts, :notify),
      stop_signal: Runtime.signal_name(Keyword.get(opts, :stop_signal, "SIGTERM")),
      stop_timeout: Keyword.get(opts, :stop_timeout, 10_000),
      exit_status_to_reason: Keyword.get(opts, :exit_status_to_reason, &default_reason/1),
      buffer_max: Keyword.get(opts, :output_buffer, 100)
    }

    Logger.metadata(crunx_id: id)

    with :ok <- register(id),
         :ok <- remove_stale(state),
         {:ok, spec, state} <- prepare_rootfs(spec, state, Keyword.get(opts, :rootfs)),
         {:ok, spec, state} <- prepare_network(spec, state, Keyword.get(opts, :network)),
         spec = prepare_cgroup(spec, state),
         :ok <- Bundle.write(state.bundle, spec),
         {:ok, daemon} <- start_daemon(state, opts) do
      {:ok, %{state | daemon: daemon, started_at: DateTime.utc_now()}}
    else
      {:error, reason, state} ->
        cleanup(state)
        {:stop, reason}

      {:error, reason} ->
        cleanup(state)
        {:stop, reason}
    end
  end

  defp random_id(), do: "c" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

  defp default_reason(0), do: :normal
  defp default_reason(status), do: {:exit_status, status}

  defp resolve_cgroup_mode(:auto), do: if(Cgroup.usable?(@cgroup_base), do: :muontrap, else: :none)
  defp resolve_cgroup_mode(mode) when mode in [:muontrap, :crun, :none], do: mode
  defp resolve_cgroup_mode(other), do: raise(ArgumentError, "invalid :cgroup #{inspect(other)}")

  defp runtime(%Runtime{} = rt, mode), do: %{rt | cgroup_manager: cgroup_manager(mode)}

  defp runtime(opts, mode) when is_list(opts),
    do: Runtime.new(Keyword.put(opts, :cgroup_manager, cgroup_manager(mode)))

  defp cgroup_manager(:crun), do: :cgroupfs
  defp cgroup_manager(_), do: :disabled

  defp cgroup_path(:none, _id, _spec), do: nil
  defp cgroup_path(:muontrap, id, _spec), do: Path.join(@cgroup_base, id)

  defp cgroup_path(:crun, id, spec) do
    case Spec.get(spec, ["linux", "cgroupsPath"]) do
      nil -> Path.join(@cgroup_base, id)
      path -> String.trim_leading(path, "/")
    end
  end

  defp validate_output!(nil), do: nil
  defp validate_output!({:logger, level}) when is_atom(level), do: {:logger, level}
  defp validate_output!({:send, pid}) when is_pid(pid) or is_atom(pid), do: {:send, pid}
  defp validate_output!(fun) when is_function(fun, 1), do: fun
  defp validate_output!(other), do: raise(ArgumentError, "invalid :output #{inspect(other)}")

  # Containers started through Crunx are findable by ID. The registry isn't
  # there when the :crunx application isn't started, which is fine.
  defp register(id) do
    if Process.whereis(Crunx.Registry) do
      case Registry.register(Crunx.Registry, id, nil) do
        {:ok, _} -> :ok
        {:error, {:already_registered, pid}} -> {:error, {:already_started, pid}}
      end
    else
      :ok
    end
  end

  # State left by an earlier container with this ID that wasn't cleaned up,
  # e.g. because the BEAM was killed.
  defp remove_stale(state) do
    if File.exists?(Path.join(state.runtime.root, state.id)) do
      _ = Runtime.delete(state.runtime, state.id, force: true)
    end

    :ok
  end

  defp prepare_rootfs(spec, state, nil), do: {:ok, spec, state}

  defp prepare_rootfs(spec, state, path) when is_binary(path),
    do: prepare_rootfs(spec, state, {Crunx.Rootfs.Directory, path})

  defp prepare_rootfs(spec, state, {module, arg}) when is_atom(module) do
    case module.prepare(state.id, arg) do
      {:ok, path, provider_state} when is_binary(path) ->
        {:ok, Spec.rootfs(spec, path), %{state | rootfs: {module, provider_state}}}

      {:error, reason} ->
        {:error, {:rootfs, reason}, state}
    end
  end

  defp prepare_network(spec, state, nil), do: {:ok, spec, state}
  defp prepare_network(spec, state, :host), do: prepare_network(spec, state, {Crunx.Network.Host, []})
  defp prepare_network(spec, state, :none), do: prepare_network(spec, state, {Crunx.Network.None, []})

  defp prepare_network(spec, state, {module, arg}) when is_atom(module) do
    case module.configure(spec, state.id, arg) do
      {:ok, spec, provider_state} ->
        {:ok, spec, %{state | network: {module, provider_state}}}

      {:error, reason} ->
        {:error, {:network, reason}, state}
    end
  end

  defp prepare_cgroup(spec, %{cgroup_mode: :crun, cgroup_path: path}),
    do: Spec.cgroups_path(spec, "/" <> path)

  defp prepare_cgroup(spec, _state), do: spec

  defp start_daemon(state, opts) do
    container = self()
    args = Runtime.run_args(state.runtime, state.id, state.bundle, Keyword.get(opts, :run, []))

    daemon_opts =
      [
        stderr_to_stdout: true,
        logger_fun: fn line -> send(container, {:crunx_output, self(), line}) end,
        exit_status_to_reason: &{:crunx_exit_status, &1},
        delay_to_sigkill: @kill_grace
      ] ++ muontrap_cgroup(state, Keyword.get(opts, :limits, %{}))

    File.mkdir_p!(state.runtime.root)

    case MuonTrap.Daemon.start_link(state.runtime.crun, args, daemon_opts) do
      {:ok, daemon} ->
        # The daemon logs every exit. Whether that's worth a log line is for
        # the owner of this container to decide.
        _ = Logger.put_process_level(daemon, :none)
        {:ok, daemon}

      {:error, reason} ->
        {:error, {:muontrap, reason}}
    end
  catch
    :exit, reason -> {:error, {:muontrap, reason}}
  end

  defp muontrap_cgroup(%{cgroup_mode: :muontrap, cgroup_path: path}, limits) do
    # MuonTrap wants at least one controller with a cgroup. `pids.max = max`
    # is the limit that isn't one.
    limits = if map_size(limits) == 0, do: default_limits(), else: limits
    [cgroup_path: path, cgroup: limits]
  end

  defp muontrap_cgroup(_state, limits) when map_size(limits) == 0, do: []

  defp muontrap_cgroup(%{cgroup_mode: mode}, _limits) do
    raise ArgumentError,
          ":limits need cgroup: :muontrap, but the cgroup mode is #{inspect(mode)}. " <>
            "With cgroup: :crun put limits in the spec with Crunx.Spec.resources/2."
  end

  defp default_limits() do
    delegated = Cgroup.delegated_controllers()

    cond do
      "pids" in delegated -> %{pids_max: :max}
      "memory" in delegated -> %{memory_max: :max}
      "cpu" in delegated -> %{cpu_weight: 100}
      true -> raise ArgumentError, "cgroup: :muontrap needs the pids, memory or cpu controller"
    end
  end

  @impl GenServer
  def handle_call(:handle, _from, state), do: {:reply, {state.runtime, state.id}, state}

  def handle_call(:info, _from, state) do
    info =
      Map.take(state, [:id, :bundle, :cgroup_mode, :cgroup_path, :paused, :started_at, :runtime])

    {:reply, info, state}
  end

  def handle_call(:output, _from, state), do: {:reply, :queue.to_list(state.buffer), state}

  def handle_call({:stop, opts}, _from, state) do
    state = %{
      state
      | stop_signal: Runtime.signal_name(opts[:signal] || state.stop_signal),
        stop_timeout: opts[:timeout] || state.stop_timeout
    }

    state = state |> graceful_stop() |> finish()
    {:stop, :normal, {:ok, state.exit_status}, state}
  end

  def handle_call({:freeze, _}, _from, %{cgroup_mode: :none} = state),
    do: {:reply, {:error, :no_cgroup}, state}

  def handle_call({:freeze, freeze?}, _from, %{cgroup_mode: :muontrap} = state) do
    result = Cgroup.write(state.cgroup_path, "cgroup.freeze", if(freeze?, do: "1", else: "0"))
    {:reply, result, update_paused(state, result, freeze?)}
  end

  def handle_call({:freeze, freeze?}, _from, %{cgroup_mode: :crun} = state) do
    result =
      case freeze? do
        true -> Runtime.pause(state.runtime, state.id)
        false -> Runtime.resume(state.runtime, state.id)
      end

    result = with {:ok, :ok} <- result, do: :ok
    {:reply, result, update_paused(state, result, freeze?)}
  end

  def handle_call(:pids, _from, %{cgroup_path: nil} = state),
    do: {:reply, {:error, :no_cgroup}, state}

  def handle_call(:pids, _from, state), do: {:reply, {:ok, Cgroup.pids(state.cgroup_path)}, state}

  def handle_call(:stats, _from, %{cgroup_path: nil} = state),
    do: {:reply, {:error, :no_cgroup}, state}

  def handle_call(:stats, _from, state), do: {:reply, {:ok, Cgroup.stats(state.cgroup_path)}, state}

  def handle_call({:update, _}, _from, %{cgroup_mode: :none} = state),
    do: {:reply, {:error, :no_cgroup}, state}

  def handle_call({:update, limits}, _from, %{cgroup_mode: :crun} = state) do
    result = with {:ok, :ok} <- Runtime.update(state.runtime, state.id, limits), do: :ok
    {:reply, result, state}
  end

  def handle_call({:update, limits}, _from, %{cgroup_mode: :muontrap} = state) do
    result =
      Enum.reduce_while(limits, :ok, fn {key, value}, :ok ->
        {file, value} = Cgroup.limit_file(key, value)

        case Cgroup.write(state.cgroup_path, file, value) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, {file, reason}}}
        end
      end)

    {:reply, result, state}
  end

  defp update_paused(state, :ok, freeze?), do: %{state | paused: freeze?}
  defp update_paused(state, _error, _freeze?), do: state

  @impl GenServer
  def handle_cast({:await_exit, pid, ref}, state) do
    {:noreply, %{state | waiters: [{pid, ref} | state.waiters]}}
  end

  @impl GenServer
  def handle_info({:crunx_output, daemon, line}, %{daemon: daemon} = state) do
    {:noreply, handle_output(state, line)}
  end

  def handle_info({:EXIT, daemon, reason}, %{daemon: daemon} = state) do
    state = finish(%{state | daemon: nil, exit_status: exit_status(reason)})
    {:stop, state.exit_status_to_reason.(state.exit_status), state}
  end

  # A linked process (the supervisor, usually) is going down.
  def handle_info({:EXIT, _pid, :normal}, state), do: {:noreply, state}
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  def handle_info(_other, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, %{daemon: nil}), do: :ok

  def terminate(_reason, state) do
    state |> graceful_stop() |> finish()
    :ok
  end

  defp exit_status(:normal), do: 0
  defp exit_status({:crunx_exit_status, status}), do: status
  # The daemon died without an exit status
  defp exit_status(_other), do: 255

  defp handle_output(state, line) do
    dispatch_output(state.output, state.id, line)

    {buffer, size} =
      cond do
        state.buffer_max <= 0 -> {state.buffer, 0}
        state.buffer_size < state.buffer_max -> {:queue.in(line, state.buffer), state.buffer_size + 1}
        true -> {:queue.in(line, :queue.drop(state.buffer)), state.buffer_size}
      end

    %{state | buffer: buffer, buffer_size: size}
  end

  defp dispatch_output(nil, _id, _line), do: :ok
  defp dispatch_output({:logger, level}, _id, line), do: Logger.log(level, String.replace_invalid(line))
  defp dispatch_output({:send, pid}, id, line), do: send(pid, {:crunx, id, {:output, line}})

  defp dispatch_output(fun, _id, line) when is_function(fun, 1) do
    fun.(line)
  rescue
    e -> Logger.warning("crunx: output function raised: #{Exception.message(e)}")
  end

  # Ask nicely, then insist. Blocks until the daemon is gone. Output that
  # arrives in the meantime is still handled.
  defp graceful_stop(%{daemon: nil} = state), do: state

  defp graceful_stop(state) do
    # A frozen cgroup can't act on a signal
    if state.paused, do: unfreeze(state)

    _ = Runtime.kill(state.runtime, state.id, state.stop_signal)

    with {:timeout, state} <- wait_daemon(state, state.stop_timeout),
         _ = Runtime.kill(state.runtime, state.id, "SIGKILL"),
         {:timeout, state} <- wait_daemon(state, @kill_grace),
         # crun itself is stuck. Closing the port makes MuonTrap kill it and,
         # with a cgroup, everything else too.
         _ = Process.exit(state.daemon, :shutdown),
         {:timeout, state} <- wait_daemon(state, @kill_grace) do
      Process.exit(state.daemon, :kill)
      {_, state} = wait_daemon(state, 1_000)
      %{state | daemon: nil, exit_status: state.exit_status || 255}
    else
      {:exited, state} -> state
    end
  end

  defp unfreeze(%{cgroup_mode: :muontrap} = state),
    do: Cgroup.write(state.cgroup_path, "cgroup.freeze", "0")

  defp unfreeze(%{cgroup_mode: :crun} = state), do: Runtime.resume(state.runtime, state.id)
  defp unfreeze(_state), do: :ok

  defp wait_daemon(state, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_daemon(state, deadline)
  end

  defp do_wait_daemon(%{daemon: daemon} = state, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:crunx_output, ^daemon, line} ->
        do_wait_daemon(handle_output(state, line), deadline)

      {:EXIT, ^daemon, reason} ->
        {:exited, %{state | daemon: nil, exit_status: exit_status(reason)}}
    after
      remaining -> {:timeout, state}
    end
  end

  # The container is gone: remove what it left and tell who's waiting.
  defp finish(state) do
    cleanup(state)

    for {pid, ref} <- state.waiters, do: send(pid, {:crunx_exit, ref, state.exit_status})
    if state.notify, do: send(state.notify, {:crunx, state.id, {:exit, state.exit_status}})

    %{state | waiters: [], notify: nil, rootfs: nil, network: nil}
  end

  defp cleanup(state) do
    # `crun run` removes its state when the container exits by itself. It
    # can't when crun was killed, or when this is :crun mode and processes
    # are left in the cgroup.
    if File.exists?(Path.join(state.runtime.root, state.id)) do
      _ = Runtime.delete(state.runtime, state.id, force: true)
    end

    Bundle.delete(state.bundle)
    release(state.network, state.id)
    release(state.rootfs, state.id)
    :ok
  end

  defp release(nil, _id), do: :ok

  defp release({module, provider_state}, id) do
    module.release(id, provider_state)
  rescue
    e -> Logger.warning("crunx: #{inspect(module)}.release/2 raised: #{Exception.message(e)}")
  end
end
