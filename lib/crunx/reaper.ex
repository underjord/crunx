defmodule Crunx.Reaper do
  @moduledoc """
  Removes containers that outlived the BEAM that started them.

  A `Crunx.Container` cleans up after itself, and with a MuonTrap cgroup the
  container's processes are killed even if the BEAM is. What can be left
  behind after a hard crash is crun's bookkeeping, a bundle directory, and,
  for containers without a MuonTrap cgroup, the container itself.

  Since containers are tied to processes of one BEAM instance, anything
  found in the state directory when the `:crunx` application starts is an
  orphan. `reap/1` kills and deletes all of it. Disable the automatic run
  with `config :crunx, reap_on_start: false` if several BEAM instances share
  a state directory.
  """

  alias Crunx.{Cgroup, Runtime}

  require Logger

  @doc """
  Kill and delete every container in the runtime's state directory and
  remove leftover bundles and cgroups. Returns the IDs that were removed.
  """
  @spec reap(Runtime.t()) :: [String.t()]
  def reap(%Runtime{} = rt \\ Runtime.new()) do
    ids =
      case Runtime.list(rt) do
        {:ok, list} -> for %{"id" => id} <- list, do: id
        {:error, _} -> []
      end

    for id <- ids do
      Logger.info("crunx: removing orphaned container #{id}")
      _ = Runtime.delete(rt, id, force: true)
    end

    remove_bundles(rt)
    remove_cgroups()
    ids
  end

  defp remove_bundles(rt) do
    dir = Runtime.bundles_dir(rt)

    with {:ok, names} <- File.ls(dir) do
      for name <- names, do: Crunx.Bundle.delete(Path.join(dir, name))
    end
  end

  # Cgroups left by a MuonTrap port that was killed before it could clean up.
  defp remove_cgroups() do
    base = Path.join(Cgroup.root(), "crunx")

    with true <- Cgroup.mounted?(), {:ok, names} <- File.ls(base) do
      for name <- names, dir = Path.join(base, name), File.dir?(dir) do
        _ = File.write(Path.join(dir, "cgroup.kill"), "1")
        rmdir_retry(dir, 20)
      end
    end
  end

  # A cgroup can only be removed once its processes have been reaped
  defp rmdir_retry(_dir, 0), do: :ok

  defp rmdir_retry(dir, attempts) do
    case File.rmdir(dir) do
      {:error, :ebusy} ->
        Process.sleep(25)
        rmdir_retry(dir, attempts - 1)

      _ ->
        :ok
    end
  end
end
