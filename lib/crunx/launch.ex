defmodule Crunx.Launch do
  @moduledoc false
  # Everything that has to happen before `crun run` can be handed to
  # MuonTrap, and everything that has to be undone afterwards. Shared by
  # Crunx.Container and Crunx.run/2.

  alias Crunx.{Bundle, Cgroup, Runtime, Spec}

  require Logger

  @cgroup_base "crunx"

  defstruct [
    :id,
    :runtime,
    :bundle,
    :cgroup_mode,
    :cgroup_path,
    :rootfs,
    :network,
    :args,
    muontrap_opts: []
  ]

  @type t() :: %__MODULE__{}

  @doc """
  Resolve options, run the providers and write the bundle.
  """
  @spec prepare(keyword()) :: {:ok, t()} | {:error, term()}
  def prepare(opts) do
    id = Runtime.validate_id!(Keyword.get_lazy(opts, :id, &random_id/0))
    spec = Keyword.get(opts, :spec) || raise ArgumentError, "the :spec option is required"
    cgroup_mode = resolve_cgroup_mode(Keyword.get(opts, :cgroup, :auto))
    runtime = runtime(Keyword.get(opts, :runtime, []), cgroup_mode)

    launch = %__MODULE__{
      id: id,
      runtime: runtime,
      bundle: Path.join(Runtime.bundles_dir(runtime), id),
      cgroup_mode: cgroup_mode,
      cgroup_path: cgroup_path(cgroup_mode, id, spec)
    }

    launch = %{launch | muontrap_opts: muontrap_cgroup(launch, Keyword.get(opts, :limits, %{}))}

    with {:stale, :ok} <- {:stale, remove_stale(launch)},
         {:ok, spec, launch} <- prepare_rootfs(spec, launch, Keyword.get(opts, :rootfs)),
         {:ok, spec, launch} <- prepare_network(spec, launch, Keyword.get(opts, :network)),
         spec = prepare_cgroup(spec, launch),
         :ok <- Bundle.write(launch.bundle, spec),
         :ok <- File.mkdir_p(runtime.root) do
      args = Runtime.run_args(runtime, id, launch.bundle, Keyword.get(opts, :run, []))
      {:ok, %{launch | args: args}}
    else
      # The ID belongs to a running container. Leave everything alone.
      {:stale, error} ->
        error

      {:error, reason, launch} ->
        cleanup(launch)
        {:error, reason}

      {:error, reason} ->
        cleanup(launch)
        {:error, reason}
    end
  end

  @doc """
  Remove what the container left behind and release the providers.
  """
  @spec cleanup(t()) :: :ok
  def cleanup(%__MODULE__{} = launch) do
    # `crun run` removes its state when the container exits by itself. It
    # can't when crun was killed, or in :crun mode when processes are left
    # in the cgroup.
    if File.exists?(Path.join(launch.runtime.root, launch.id)) do
      _ = Runtime.delete(launch.runtime, launch.id, force: true)
    end

    Bundle.delete(launch.bundle)
    release(launch.network, launch.id)
    release(launch.rootfs, launch.id)
    :ok
  end

  @doc false
  @spec random_id() :: String.t()
  def random_id(), do: "c" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

  defp resolve_cgroup_mode(:auto),
    do: if(Cgroup.usable?(@cgroup_base), do: :muontrap, else: :none)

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

  defp muontrap_cgroup(%{cgroup_mode: :muontrap, cgroup_path: path}, limits) do
    # MuonTrap wants at least one controller with a cgroup. `pids.max = max`
    # is the limit that isn't one.
    limits = if map_size(limits) == 0, do: default_limits(), else: limits
    [cgroup_path: path, cgroup: limits]
  end

  defp muontrap_cgroup(_launch, limits) when map_size(limits) == 0, do: []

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

  # State left by an earlier container with this ID that wasn't cleaned up,
  # e.g. because the BEAM was killed. Not to be confused with a container of
  # that ID that is running right now.
  defp remove_stale(launch) do
    case running(launch.id) do
      nil ->
        if File.exists?(Path.join(launch.runtime.root, launch.id)) do
          _ = Runtime.delete(launch.runtime, launch.id, force: true)
        end

        :ok

      pid ->
        {:error, {:already_started, pid}}
    end
  end

  defp running(id) do
    with pid when is_pid(pid) <- Process.whereis(Crunx.Registry),
         [{owner, _}] when owner != self() <- Registry.lookup(Crunx.Registry, id) do
      owner
    else
      _ -> nil
    end
  end

  defp prepare_rootfs(spec, launch, nil), do: {:ok, spec, launch}

  defp prepare_rootfs(spec, launch, path) when is_binary(path),
    do: prepare_rootfs(spec, launch, {Crunx.Rootfs.Directory, path})

  defp prepare_rootfs(spec, launch, {module, arg}) when is_atom(module) do
    case module.prepare(launch.id, arg) do
      {:ok, path, provider_state} when is_binary(path) ->
        {:ok, Spec.rootfs(spec, path), %{launch | rootfs: {module, provider_state}}}

      {:error, reason} ->
        {:error, {:rootfs, reason}, launch}
    end
  end

  defp prepare_network(spec, launch, nil), do: {:ok, spec, launch}

  defp prepare_network(spec, launch, :host),
    do: prepare_network(spec, launch, {Crunx.Network.Host, []})

  defp prepare_network(spec, launch, :none),
    do: prepare_network(spec, launch, {Crunx.Network.None, []})

  defp prepare_network(spec, launch, {module, arg}) when is_atom(module) do
    case module.configure(spec, launch.id, arg) do
      {:ok, spec, provider_state} ->
        {:ok, spec, %{launch | network: {module, provider_state}}}

      {:error, reason} ->
        {:error, {:network, reason}, launch}
    end
  end

  defp prepare_cgroup(spec, %{cgroup_mode: :crun, cgroup_path: path}),
    do: Spec.cgroups_path(spec, "/" <> path)

  defp prepare_cgroup(spec, _launch), do: spec

  defp release(nil, _id), do: :ok

  defp release({module, provider_state}, id) do
    module.release(id, provider_state)
    :ok
  rescue
    e ->
      Logger.warning("crunx: #{inspect(module)}.release/2 raised: #{Exception.message(e)}")
      :ok
  end
end
