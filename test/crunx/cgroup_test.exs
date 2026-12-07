defmodule Crunx.CgroupTest do
  use ExUnit.Case, async: true

  alias Crunx.Cgroup

  test "limit_file/2 maps limits to cgroup files" do
    assert Cgroup.limit_file(:memory_max, 1024) == {"memory.max", "1024"}
    assert Cgroup.limit_file(:memory_max, :max) == {"memory.max", "max"}
    assert Cgroup.limit_file(:memory_swap_max, 0) == {"memory.swap.max", "0"}
    assert Cgroup.limit_file(:memory_oom_group, true) == {"memory.oom.group", "1"}
    assert Cgroup.limit_file(:cpu_idle, false) == {"cpu.idle", "0"}
    assert Cgroup.limit_file(:cpu_max, {50_000, 100_000}) == {"cpu.max", "50000 100000"}
    assert Cgroup.limit_file(:cpu_max, {:max, 100_000}) == {"cpu.max", "max 100000"}
    assert Cgroup.limit_file(:cpuset_cpus, "0-3") == {"cpuset.cpus", "0-3"}
    assert Cgroup.limit_file("pids.max", 5) == {"pids.max", "5"}
  end

  test "root/0" do
    assert Cgroup.root() == "/sys/fs/cgroup"
  end

  test "a cgroup that doesn't exist has no pids and no stats" do
    assert Cgroup.pids("crunx/no-such-cgroup") == []
    assert Cgroup.stats("crunx/no-such-cgroup") == %{}
    assert {:error, :enoent} = Cgroup.read("crunx/no-such-cgroup", "pids.max")
    assert {:error, _} = Cgroup.write("crunx/no-such-cgroup", "pids.max", "1")
    refute Cgroup.usable?("crunx/no-such-cgroup")
  end

  test "what's delegated is a subset of what's available" do
    assert Cgroup.delegated_controllers() -- Cgroup.controllers() == []
    assert is_boolean(Cgroup.mounted?())
    assert is_boolean(Cgroup.supported?())
  end
end
