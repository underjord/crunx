defmodule Crunx.Cgroup do
  @moduledoc """
  Helpers for the cgroup v2 hierarchy.

  Crunx only supports cgroup v2 (the unified hierarchy at `/sys/fs/cgroup`),
  the same as MuonTrap 2 and what crun prefers. Nerves systems don't mount
  it at boot. `setup/1` does, and the `:crunx` application calls it when it
  starts unless `config :crunx, setup_cgroups: false`.
  """

  require Logger

  @root "/sys/fs/cgroup"

  @doc "The cgroup v2 mount point."
  @spec root() :: Path.t()
  def root(), do: @root

  @doc "Is a cgroup v2 hierarchy mounted at `/sys/fs/cgroup`?"
  @spec mounted?() :: boolean()
  def mounted?(), do: File.exists?(Path.join(@root, "cgroup.controllers"))

  @doc "Does the kernel support cgroup v2 at all?"
  @spec supported?() :: boolean()
  def supported?() do
    case File.read("/proc/filesystems") do
      {:ok, data} -> data |> String.split() |> Enum.member?("cgroup2")
      _ -> false
    end
  end

  @doc """
  Controllers available at the root, like `["cpu", "memory", "pids"]`.
  """
  @spec controllers() :: [String.t()]
  def controllers(), do: read_words(Path.join(@root, "cgroup.controllers"))

  @doc """
  Controllers the root passes on to child cgroups. Only these can be used
  for limits on containers.
  """
  @spec delegated_controllers() :: [String.t()]
  def delegated_controllers(), do: read_words(Path.join(@root, "cgroup.subtree_control"))

  defp read_words(path) do
    case File.read(path) do
      {:ok, data} -> String.split(data)
      _ -> []
    end
  end

  @doc """
  Can MuonTrap put containers in cgroups below `base`?

  True when cgroup v2 is mounted, at least one controller is delegated and
  the base directory exists and is writable.
  """
  @spec usable?(String.t()) :: boolean()
  def usable?(base \\ "crunx") do
    dir = Path.join(@root, base)

    mounted?() and delegated_controllers() != [] and
      match?({:ok, %File.Stat{type: :directory, access: :read_write}}, File.stat(dir))
  end

  @doc """
  Get cgroup v2 ready for containers. Idempotent.

    1. Mounts cgroup2 at `/sys/fs/cgroup` if nothing is mounted there (the
       usual state of a Nerves device)
    2. Delegates every available controller to child cgroups
    3. Creates the `base` cgroup that container cgroups go under

  Needs root. Returns `{:error, reason}` when the kernel has no cgroup v2
  support or something couldn't be written. Crunx then runs containers
  without cgroups.
  """
  @spec setup(String.t()) :: :ok | {:error, term()}
  def setup(base \\ "crunx") do
    with :ok <- ensure_mounted(),
         :ok <- delegate_controllers(@root),
         :ok <- mkdir(Path.join(@root, base)) do
      _ = delegate_controllers(Path.join(@root, base))
      :ok
    end
  end

  defp ensure_mounted() do
    cond do
      mounted?() ->
        :ok

      not supported?() ->
        {:error, :cgroup2_not_supported}

      true ->
        case MuonTrap.cmd("mount", ["-t", "cgroup2", "none", @root], stderr_to_stdout: true) do
          {_, 0} -> :ok
          {out, _} -> {:error, {:mount_failed, String.trim(out)}}
        end
    end
  rescue
    e in ErlangError -> {:error, {:mount_failed, e.original}}
  end

  # Controllers have to be enabled one write at a time: a single write with
  # several controllers fails as a whole if any one of them can't be enabled.
  defp delegate_controllers(dir) do
    available = read_words(Path.join(dir, "cgroup.controllers"))
    enabled = read_words(Path.join(dir, "cgroup.subtree_control"))

    for controller <- available -- enabled do
      case File.write(Path.join(dir, "cgroup.subtree_control"), "+" <> controller) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.debug("crunx: can't delegate #{controller} in #{dir}: #{reason}")
      end
    end

    :ok
  end

  defp mkdir(dir) do
    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, reason} -> {:error, {:mkdir_failed, dir, reason}}
    end
  end

  @doc """
  Host pids of every process in the cgroup `path` (relative to the cgroup
  root) and the cgroups below it.
  """
  @spec pids(String.t()) :: [pos_integer()]
  def pids(path) do
    dir = Path.join(@root, path)

    children =
      case File.ls(dir) do
        {:ok, names} -> Enum.filter(names, &File.dir?(Path.join(dir, &1)))
        _ -> []
      end

    own = dir |> Path.join("cgroup.procs") |> read_words() |> Enum.map(&String.to_integer/1)
    own ++ Enum.flat_map(children, &pids(Path.join(path, &1)))
  end

  @stat_files ~w(memory.current memory.peak memory.swap.current memory.events memory.stat
                 cpu.stat pids.current pids.peak pids.events io.stat cgroup.events)

  @doc """
  Read the statistics files of the cgroup `path`.

  Returns a map keyed by cgroup file name. Single-value files become
  integers, flat keyed files (like `cpu.stat`) become maps. Files that don't
  exist because a controller isn't enabled are left out.
  """
  @spec stats(String.t()) :: %{optional(String.t()) => term()}
  def stats(path) do
    dir = Path.join(@root, path)

    for file <- @stat_files, {:ok, data} <- [File.read(Path.join(dir, file))], into: %{} do
      {file, parse(file, String.trim(data))}
    end
  end

  defp parse("io.stat", data), do: data

  defp parse(_file, data) do
    case Integer.parse(data) do
      {int, ""} -> int
      _ -> data |> String.split("\n", trim: true) |> Map.new(&parse_keyed_line/1)
    end
  end

  defp parse_keyed_line(line) do
    case String.split(line, " ", parts: 2) do
      [key, value] -> {key, int_or_string(value)}
      [key] -> {key, nil}
    end
  end

  defp int_or_string(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> value
    end
  end

  @doc """
  Translate one entry of a limits map into a cgroup file name and the value
  to write.

  Keys are cgroup v2 file names with `_` for `.`, as in MuonTrap's `:cgroup`
  option:

      iex> Crunx.Cgroup.limit_file(:memory_max, 1024)
      {"memory.max", "1024"}
      iex> Crunx.Cgroup.limit_file(:cpu_max, {50_000, 100_000})
      {"cpu.max", "50000 100000"}
      iex> Crunx.Cgroup.limit_file(:pids_max, :max)
      {"pids.max", "max"}
  """
  @spec limit_file(atom() | String.t(), term()) :: {String.t(), String.t()}
  def limit_file(key, value) do
    file = key |> to_string() |> String.replace("_", ".")
    {file, limit_value(value)}
  end

  defp limit_value(:max), do: "max"
  defp limit_value(true), do: "1"
  defp limit_value(false), do: "0"
  defp limit_value({:max, period}), do: "max #{period}"
  defp limit_value({quota, period}), do: "#{quota} #{period}"
  defp limit_value(value) when is_integer(value) or is_binary(value), do: to_string(value)

  @doc "Read a file from the cgroup `path`."
  @spec read(String.t(), String.t()) :: {:ok, String.t()} | {:error, File.posix()}
  def read(path, file) do
    with {:ok, data} <- File.read(Path.join([@root, path, file])), do: {:ok, String.trim(data)}
  end

  @doc "Write a file in the cgroup `path`."
  @spec write(String.t(), String.t(), String.t()) :: :ok | {:error, File.posix()}
  def write(path, file, value), do: File.write(Path.join([@root, path, file]), value)
end
