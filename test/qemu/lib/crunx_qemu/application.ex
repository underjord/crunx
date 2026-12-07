defmodule CrunxQemu.Application do
  @moduledoc false
  use Application

  @impl Application
  def start(_type, _args) do
    children =
      if Application.get_env(:crunx_qemu, :autorun, true) and Nerves.Runtime.mix_target() != :host do
        [{Task, &CrunxQemu.Runner.run_and_poweroff/0}]
      else
        []
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: CrunxQemu.Supervisor)
  end
end
