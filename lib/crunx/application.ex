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

    children = [
      {Registry, keys: :unique, name: Crunx.Registry},
      {DynamicSupervisor, name: Crunx.ContainerSupervisor, strategy: :one_for_one}
    ]

    Supervisor.start_link(children, strategy: :one_for_all, name: Crunx.Supervisor)
  end
end
