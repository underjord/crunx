defmodule Crunx.Error do
  @moduledoc """
  A failed crun invocation.

    * `:command` - the crun subcommand and its arguments
    * `:status` - crun's exit status, or `nil` if it couldn't be run at all
    * `:message` - what crun printed
    * `:reason` - a coarse classification: `:not_found` (no such container),
      `:already_exists`, `:not_running`, `:crun_failed` or, when crun
      couldn't be executed, the POSIX error such as `:enoent`
  """

  defexception [:command, :status, :message, reason: :crun_failed]

  @type t() :: %__MODULE__{
          command: String.t(),
          status: non_neg_integer() | nil,
          message: String.t(),
          reason: atom()
        }

  @impl Exception
  def message(%__MODULE__{} = e) do
    status = if e.status, do: " exited with status #{e.status}", else: " failed"
    "crun #{e.command}#{status}: #{e.message}"
  end
end
