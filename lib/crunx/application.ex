defmodule Crunx.Application do
  @moduledoc false
  use Application

  require Logger

  @impl Application
  def start(_type, _args) do
    if Application.get_env(:crunx, :setup_cgroups, true) do
      case Crunx.Cgroup.setup() do
        :ok -> :ok
        {:error, reason} -> Logger.debug("crunx: running without cgroups: #{inspect(reason)}")
      end
    end

    if Application.get_env(:crunx, :reap_on_start, true) do
      Crunx.Reaper.reap()
    end

    _ = :logger.add_primary_filter(:crunx_daemon, {&__MODULE__.filter_daemon_logs/2, []})

    children = [
      {Registry, keys: :unique, name: Crunx.Registry},
      {DynamicSupervisor, name: Crunx.ContainerSupervisor, strategy: :one_for_one}
    ]

    Supervisor.start_link(children, strategy: :one_for_all, name: Crunx.Supervisor)
  end

  @impl Application
  def stop(_state) do
    _ = :logger.remove_primary_filter(:crunx_daemon)
    :ok
  end

  @doc false
  # Drops the "Process exited" messages of the MuonTrap.Daemon behind a
  # Crunx.Container. Crash reports from that process are kept.
  @spec filter_daemon_logs(:logger.log_event(), term()) :: :stop | :ignore
  def filter_daemon_logs(%{meta: %{crunx_daemon: _}, msg: {:string, _}}, _extra), do: :stop
  def filter_daemon_logs(_event, _extra), do: :ignore
end
