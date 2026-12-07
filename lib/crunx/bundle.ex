defmodule Crunx.Bundle do
  @moduledoc """
  OCI bundles: a directory holding a `config.json` that points at a root
  filesystem.

  Crunx doesn't copy or own root filesystems. A bundle written by this
  module is only the directory and the `config.json`. The spec's `root.path`
  says where the root filesystem is. Relative paths are resolved by crun
  against the bundle directory, so if you use one, put the root filesystem
  there yourself.
  """

  alias Crunx.Spec

  @doc """
  Write `spec` as `config.json` into `dir`, creating the directory.

  The spec is checked with `Crunx.Spec.validate/1` first.
  """
  @spec write(Path.t(), Spec.t()) :: :ok | {:error, term()}
  def write(dir, spec) do
    with :ok <- Spec.validate(spec),
         :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700) do
      File.write(config_path(dir), Spec.to_json(spec))
    else
      {:error, [_ | _] = problems} -> {:error, {:invalid_spec, problems}}
      {:error, reason} -> {:error, {:bundle, dir, reason}}
    end
  end

  @doc "Read the spec back from a bundle directory."
  @spec read(Path.t()) :: {:ok, Spec.t()} | {:error, term()}
  def read(dir), do: Spec.read(config_path(dir))

  @doc "Path to the bundle's `config.json`."
  @spec config_path(Path.t()) :: Path.t()
  def config_path(dir), do: Path.join(dir, "config.json")

  @doc """
  The absolute path of the bundle's root filesystem.
  """
  @spec rootfs_path(Path.t(), Spec.t()) :: Path.t()
  def rootfs_path(dir, spec), do: Path.expand(Spec.get(spec, ["root", "path"], "rootfs"), dir)

  @doc """
  Remove a bundle directory written by `write/2`.

  Only the `config.json` and the directory itself are removed. If anything
  else is in there, such as a root filesystem, it's left alone.
  """
  @spec delete(Path.t()) :: :ok
  def delete(dir) do
    _ = File.rm(config_path(dir))
    _ = File.rmdir(dir)
    :ok
  end
end
