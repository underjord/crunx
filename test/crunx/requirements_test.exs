defmodule Crunx.RequirementsTest do
  use ExUnit.Case, async: true

  alias Crunx.Requirements

  test "check/0 covers the things the documentation promises" do
    checks = Requirements.check()
    ids = Enum.map(checks, & &1.id)

    assert ids == Enum.uniq(ids)

    for id <-
          ~w(crun root_user state_dir mount_namespace pid_namespace uts_namespace ipc_namespace
                 network_namespace cgroup_namespace user_namespace proc_fs sysfs tmpfs devpts mqueue
                 overlayfs cgroup_v2 pids_controller memory_controller cpu_controller cgroup_kill
                 seccomp pivot_root)a do
      assert id in ids
    end

    for check <- checks do
      assert check.status in [:ok, :missing, :unknown]
      assert is_boolean(check.required)
      assert is_binary(check.description)
      assert is_nil(check.detail) or is_binary(check.detail)
    end
  end

  test "the bundled crun is found" do
    assert %{status: :ok, required: true, detail: "crun " <> _} =
             Enum.find(Requirements.check(), &(&1.id == :crun))
  end

  test "optional features are never required" do
    optional = ~w(user_namespace cgroup_v2 seccomp overlayfs mqueue pivot_root network_namespace)a
    for check <- Requirements.check(), check.id in optional, do: refute(check.required)
  end

  test "ok?/0 and missing/0 agree with check/0" do
    checks = Requirements.check()
    assert Requirements.ok?() == Enum.all?(checks, &(not &1.required or &1.status == :ok))

    assert Enum.map(Requirements.missing(), & &1.id) ==
             for(c <- checks, c.status != :ok, do: c.id)
  end

  test "report/0 has a line per check" do
    report = Requirements.report()
    assert length(String.split(report, "\n")) == length(Requirements.check())
    assert report =~ ~r/^\[ok\]\s+crun: /m
  end
end
