defmodule Crunx.Integration.ContainerTest do
  use Crunx.ContainerCase, async: false

  @moduletag :container
  # Containers that fail or get killed on purpose leave crash reports
  @moduletag capture_log: true

  # Emulated hardware is slow to start processes
  @start_timeout 60_000

  defp start_container(rootfs, script, opts \\ []) do
    id = Keyword.get_lazy(opts, :id, &unique_id/0)

    opts =
      [id: id, spec: sh(script), rootfs: rootfs, output: {:send, self()}, stop_timeout: 20_000]
      |> Keyword.merge(opts)

    pid = start_supervised!({Container, opts}, id: id, restart: :temporary)
    {id, pid}
  end

  describe "lifecycle" do
    test "starts, reports state and stops", %{rootfs: rootfs} do
      {id, pid} = start_container(rootfs, until_term(7))

      assert {:ok, os_pid} = Container.await_running(pid, @start_timeout)
      assert os_pid_alive?(os_pid)
      assert_output(id, "ready")

      assert {:ok, %{"id" => ^id, "status" => "running", "pid" => ^os_pid}} = Container.state(pid)
      assert %{id: ^id, paused: false, cgroup_mode: mode} = Container.info(pid)
      assert mode in [:muontrap, :none]

      ref = Process.monitor(pid)
      assert {:ok, 7} = Container.stop(pid)
      assert_receive {:DOWN, ^ref, _, _, :normal}

      refute os_pid_alive?(os_pid)
      assert {:error, %Crunx.Error{reason: :not_found}} = Runtime.state(Runtime.new(), id)
    end

    test "a container that exits by itself stops the process and notifies", %{rootfs: rootfs} do
      Process.flag(:trap_exit, true)
      id = unique_id()

      {:ok, pid} =
        Container.start_link(
          id: id,
          spec: sh("echo out; exit 5"),
          rootfs: rootfs,
          output: {:send, self()},
          notify: self()
        )

      assert_receive {:crunx, ^id, {:output, "out"}}, @start_timeout
      assert_receive {:crunx, ^id, {:exit, 5}}, @start_timeout
      assert_receive {:EXIT, ^pid, {:exit_status, 5}}
    end

    test "exit status 0 is a normal exit", %{rootfs: rootfs} do
      Process.flag(:trap_exit, true)
      {:ok, pid} = Container.start_link(spec: sh("true"), rootfs: rootfs)
      assert_receive {:EXIT, ^pid, :normal}, @start_timeout
    end

    test ":exit_status_to_reason maps the exit status", %{rootfs: rootfs} do
      Process.flag(:trap_exit, true)

      {:ok, pid} =
        Container.start_link(
          spec: sh("exit 9"),
          rootfs: rootfs,
          exit_status_to_reason: fn status -> {:shutdown, {:status, status}} end
        )

      assert_receive {:EXIT, ^pid, {:shutdown, {:status, 9}}}, @start_timeout
    end

    test "await_exit/2 returns the exit status", %{rootfs: rootfs} do
      {_id, pid} =
        start_container(rootfs, "sleep 1; exit 4", exit_status_to_reason: fn _ -> :normal end)

      assert {:ok, 4} = Container.await_exit(pid, @start_timeout)
    end

    test "await_exit/2 times out while the container runs", %{rootfs: rootfs} do
      {_id, pid} = start_container(rootfs, until_term())
      assert {:error, :timeout} = Container.await_exit(pid, 100)
    end

    test "stop escalates to SIGKILL when the stop signal is ignored", %{rootfs: rootfs} do
      {id, pid} = start_container(rootfs, "trap '' TERM; echo ready; while :; do sleep 1; done")
      assert_output(id, "ready", @start_timeout)

      # 128 + SIGKILL
      assert {:ok, 137} = Container.stop(pid, timeout: 1_000)
    end

    test "stop uses the configured stop signal", %{rootfs: rootfs} do
      {id, pid} =
        start_container(rootfs, "trap 'exit 11' USR1; echo ready; while :; do sleep 1; done",
          stop_signal: :usr1
        )

      assert_output(id, "ready", @start_timeout)
      assert {:ok, 11} = Container.stop(pid)
    end

    test "kill/2 sends a signal", %{rootfs: rootfs} do
      {id, pid} =
        start_container(rootfs, "trap 'echo got hup' HUP; echo ready; while :; do sleep 1; done")

      assert_output(id, "ready", @start_timeout)
      assert :ok = Container.kill(pid, "SIGHUP")
      assert_output(id, "got hup")
    end

    test "crun's error ends up in the output when the container can't start", %{rootfs: rootfs} do
      Process.flag(:trap_exit, true)
      id = unique_id()

      {:ok, pid} =
        Container.start_link(
          id: id,
          spec: spec(["/bin/no-such-command"]),
          rootfs: rootfs,
          output: {:send, self()}
        )

      assert_output(id, "no-such-command", @start_timeout)
      assert_receive {:EXIT, ^pid, {:exit_status, status}}, @start_timeout
      assert status != 0
    end

    test "setup errors fail the start" do
      Process.flag(:trap_exit, true)

      assert {:error, {:rootfs, {:rootfs_not_found, _}}} =
               Container.start_link(spec: sh("true"), rootfs: "/no/such/rootfs")
    end

    test "IDs are unique among running containers", %{rootfs: rootfs} do
      Process.flag(:trap_exit, true)
      {id, pid} = start_container(rootfs, until_term())

      assert {:error, {:already_started, ^pid}} =
               Container.start_link(id: id, spec: sh("true"), rootfs: rootfs)

      # and the running one was left alone
      assert {:ok, _} = Container.await_running(pid, @start_timeout)
    end
  end

  describe "cleanup" do
    test "terminating the process stops the container", %{rootfs: rootfs} do
      {id, pid} = start_container(rootfs, until_term())
      {:ok, os_pid} = Container.await_running(pid, @start_timeout)
      assert_output(id, "ready", @start_timeout)

      :ok = stop_supervised(id)

      refute os_pid_alive?(os_pid)
      rt = Runtime.new()
      assert {:error, %{reason: :not_found}} = Runtime.state(rt, id)
      refute File.exists?(Path.join(Runtime.bundles_dir(rt), id))
    end

    test "killing the process kills the container", %{rootfs: rootfs} do
      id = unique_id()
      {:ok, pid} = Container.start(id: id, spec: sh(until_term()), rootfs: rootfs)
      {:ok, os_pid} = Container.await_running(pid, @start_timeout)

      # No terminate/2, no chance to clean up: this is MuonTrap's job
      Process.exit(pid, :kill)

      wait_until(fn -> not os_pid_alive?(os_pid) end, 30_000)
    end

    test "a new container can reuse the ID of a killed one", %{rootfs: rootfs} do
      id = unique_id()
      {:ok, pid} = Container.start(id: id, spec: sh(until_term()), rootfs: rootfs)
      {:ok, os_pid} = Container.await_running(pid, @start_timeout)
      Process.exit(pid, :kill)
      wait_until(fn -> not os_pid_alive?(os_pid) and Crunx.whereis(id) == nil end, 30_000)

      {^id, pid} = start_container(rootfs, until_term(), id: id)
      assert {:ok, _} = Container.await_running(pid, @start_timeout)
    end
  end

  describe "output" do
    test "is buffered", %{rootfs: rootfs} do
      {id, pid} =
        start_container(rootfs, "for i in 1 2 3 4 5; do echo line $i; done; #{until_term()}",
          output_buffer: 3
        )

      assert_output(id, "ready", @start_timeout)
      assert Container.output(pid) == ["line 4", "line 5", "ready"]
    end

    test "goes to a function", %{rootfs: rootfs} do
      test = self()

      {_id, _pid} =
        start_container(rootfs, "echo to fun; #{until_term()}", output: &send(test, {:line, &1}))

      assert_receive {:line, "to fun"}, @start_timeout
    end

    test "goes to the logger", %{rootfs: rootfs} do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {_id, pid} =
            start_container(rootfs, "echo to the log; #{until_term()}",
              output: {:logger, :warning}
            )

          wait_until(fn -> "ready" in Container.output(pid) end, @start_timeout)
        end)

      assert log =~ "to the log"
    end
  end

  describe "exec" do
    test "runs a command in the container", %{rootfs: rootfs} do
      {id, pid} =
        start_container(rootfs, until_term(), spec: sh(until_term(), hostname: "exec-test"))

      assert_output(id, "ready", @start_timeout)

      assert {"exec-test\n", 0} = Container.exec(pid, ["cat", "/proc/sys/kernel/hostname"])
      assert {"", 3} = Container.exec(pid, ["sh", "-c", "exit 3"])

      assert {"value /proc\n", 0} =
               Container.exec(pid, ["sh", "-c", "echo $VAR $PWD"],
                 env: %{"VAR" => "value"},
                 cwd: "/proc"
               )

      assert {uid, 0} =
               Container.exec(pid, ["sh", "-c", "grep ^Uid: /proc/self/status"], user: "42:42")

      assert uid =~ ~r/Uid:\s+42/
    end

    test "sees the container's processes", %{rootfs: rootfs} do
      {id, pid} = start_container(rootfs, until_term())
      assert_output(id, "ready", @start_timeout)

      # PID 1 in there is the container's shell, not the host's init
      assert {cmdline, 0} = Container.exec(pid, ["cat", "/proc/1/cmdline"])
      assert cmdline =~ "trap"
    end
  end

  describe "the Crunx API" do
    test "start_container/1, list/0, whereis/1, exec/3, state/1 and stop_container/2", %{
      rootfs: rootfs
    } do
      id = unique_id()

      assert {:ok, pid} =
               Crunx.start_container(
                 id: id,
                 spec: sh(until_term(2)),
                 rootfs: rootfs,
                 output: {:send, self()}
               )

      assert_output(id, "ready", @start_timeout)

      assert Crunx.whereis(id) == pid
      assert {id, pid} in Crunx.list()
      assert {:ok, %{"status" => "running"}} = Crunx.state(id)
      assert {"hi\n", 0} = Crunx.exec(id, ["sh", "-c", "echo hi"])
      assert {:ok, _} = Container.state(Crunx.via(id))

      assert {:ok, 2} = Crunx.stop_container(id)
      wait_until(fn -> Crunx.whereis(id) == nil end)
      refute {id, pid} in Crunx.list()

      assert {:error, :not_found} = Crunx.stop_container(id)
      assert {:error, :not_found} = Crunx.state(id)
      assert_raise ArgumentError, fn -> Crunx.exec(id, ["true"]) end
    end

    test "containers under Crunx's supervisor are not restarted by default", %{rootfs: rootfs} do
      id = unique_id()
      {:ok, pid} = Crunx.start_container(id: id, spec: sh("exit 0"), rootfs: rootfs)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, _, _, _}, @start_timeout
      Process.sleep(200)
      assert Crunx.whereis(id) == nil
    end

    test "a supervisor restarts a :transient container that fails", %{rootfs: rootfs} do
      id = unique_id()
      dir = tmp_dir("restart")
      # Fails the first time, runs the second
      script =
        "if [ -e /data/again ]; then #{until_term()}; else echo x > /data/again; exit 1; fi"

      ExUnit.CaptureLog.capture_log(fn ->
        {:ok, _} =
          Crunx.start_container(
            id: id,
            spec: sh(script) |> Spec.bind(dir, "/data"),
            rootfs: rootfs,
            restart: :transient,
            output: {:send, self()}
          )

        assert_output(id, "ready", @start_timeout)
      end)

      assert {:ok, 0} = Crunx.stop_container(id)
      File.rm!(Path.join(dir, "again"))
      File.rmdir!(dir)
    end
  end

  describe "without a cgroup" do
    test "containers run and stop", %{rootfs: rootfs} do
      {id, pid} = start_container(rootfs, until_term(6), cgroup: :none)
      assert_output(id, "ready", @start_timeout)

      assert %{cgroup_mode: :none, cgroup_path: nil} = Container.info(pid)
      assert {:error, :no_cgroup} = Container.pause(pid)
      assert {:error, :no_cgroup} = Container.stats(pid)
      assert {:error, :no_cgroup} = Container.pids(pid)
      assert {:error, :no_cgroup} = Container.update(pid, %{pids_max: 5})

      assert {:ok, 6} = Container.stop(pid)
    end

    test "limits are rejected", %{rootfs: rootfs} do
      Process.flag(:trap_exit, true)

      assert {:error, {%ArgumentError{}, _}} =
               Container.start_link(
                 spec: sh("true"),
                 rootfs: rootfs,
                 cgroup: :none,
                 limits: %{pids_max: 5}
               )
    end
  end

  describe "with a MuonTrap cgroup" do
    @describetag :cgroup

    test "the container's processes are in the cgroup and limits apply", %{rootfs: rootfs} do
      {id, pid} =
        start_container(rootfs, until_term(), cgroup: :muontrap, limits: %{pids_max: 20})

      {:ok, os_pid} = Container.await_running(pid, @start_timeout)
      assert_output(id, "ready", @start_timeout)

      assert %{cgroup_mode: :muontrap, cgroup_path: path} = Container.info(pid)
      assert path == "crunx/" <> id
      assert {:ok, "20"} = Crunx.Cgroup.read(path, "pids.max")

      assert {:ok, pids} = Container.pids(pid)
      assert os_pid in pids

      assert {:ok, %{"pids.current" => current}} = Container.stats(pid)
      assert current >= 2

      assert :ok = Container.update(pid, %{pids_max: 30})
      assert {:ok, "30"} = Crunx.Cgroup.read(path, "pids.max")

      assert {:ok, _} = Container.stop(pid)
      wait_until(fn -> not File.exists?(Path.join(Crunx.Cgroup.root(), path)) end)
    end

    test "the pids limit stops a fork bomb", %{rootfs: rootfs} do
      # The subshell runs into the limit. PID 1 stays around to be inspected.
      bomb = "(for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do sleep 30 & done) 2>/dev/null"

      {id, pid} =
        start_container(rootfs, bomb <> "; " <> until_term(),
          cgroup: :muontrap,
          limits: %{pids_max: 8}
        )

      assert_output(id, "ready", @start_timeout)

      assert {:ok, %{"pids.events" => %{"max" => hits}, "pids.current" => current}} =
               Container.stats(pid)

      assert hits > 0
      assert current <= 8
      assert {:ok, _} = Container.stop(pid, timeout: 1_000)
    end

    test "pause and resume freeze and thaw the container", %{rootfs: rootfs} do
      {id, pid} =
        start_container(rootfs, "echo ready; while :; do echo tick; sleep 1; done",
          cgroup: :muontrap
        )

      assert_output(id, "tick", @start_timeout)

      assert :ok = Container.pause(pid)
      assert %{paused: true} = Container.info(pid)
      %{cgroup_path: path} = Container.info(pid)
      wait_until(fn -> match?({:ok, "frozen 1" <> _}, cgroup_events(path)) end)

      flush_output(id)
      refute_receive {:crunx, ^id, {:output, "tick"}}, 2_500

      assert :ok = Container.resume(pid)
      assert %{paused: false} = Container.info(pid)
      assert_output(id, "tick")

      # A paused container can still be stopped
      assert :ok = Container.pause(pid)
      assert {:ok, _} = Container.stop(pid, timeout: 1_000)
    end

    test "processes that escape the container's process tree are killed too", %{rootfs: rootfs} do
      # A background process in its own session survives a signal to PID 1's
      # process group. It doesn't survive the cgroup being killed.
      {id, pid} = start_container(rootfs, "(sleep 600 &) ; #{until_term()}", cgroup: :muontrap)
      assert_output(id, "ready", @start_timeout)
      {:ok, pids} = Container.pids(pid)

      Process.exit(pid, :kill)

      wait_until(fn -> Enum.all?(pids, &(not os_pid_alive?(&1))) end, 30_000)
    end

    @tag :memory_cgroup
    test "memory limits are applied", %{rootfs: rootfs} do
      limit = 32 * 1024 * 1024

      {id, pid} =
        start_container(rootfs, until_term(), cgroup: :muontrap, limits: %{memory_max: limit})

      assert_output(id, "ready", @start_timeout)

      %{cgroup_path: path} = Container.info(pid)
      assert {:ok, Integer.to_string(limit)} == Crunx.Cgroup.read(path, "memory.max")
      assert {:ok, %{"memory.current" => used}} = Container.stats(pid)
      assert used > 0
    end
  end

  describe "with a crun-managed cgroup" do
    @describetag :cgroup

    test "crun creates the cgroup and applies the spec's resources", %{rootfs: rootfs} do
      id = unique_id()
      spec = sh(until_term()) |> Spec.resources(%{"pids" => %{"limit" => 25}})
      {^id, pid} = start_container(rootfs, "", id: id, spec: spec, cgroup: :crun)
      {:ok, os_pid} = Container.await_running(pid, @start_timeout)
      assert_output(id, "ready", @start_timeout)

      assert %{cgroup_mode: :crun, cgroup_path: path} = Container.info(pid)
      assert path == "crunx/" <> id
      assert {:ok, "25"} = Crunx.Cgroup.read(path, "pids.max")
      assert {:ok, pids} = Container.pids(pid)
      assert os_pid in pids

      assert :ok = Container.update(pid, %{"pids" => %{"limit" => 35}})
      assert {:ok, "35"} = Crunx.Cgroup.read(path, "pids.max")

      assert :ok = Container.pause(pid)
      assert {:ok, %{"status" => "paused"}} = Container.state(pid)
      assert :ok = Container.resume(pid)
      assert {:ok, %{"status" => "running"}} = Container.state(pid)

      assert {:ok, _} = Container.stop(pid)
      wait_until(fn -> not File.exists?(Path.join(Crunx.Cgroup.root(), path)) end)
    end
  end

  defp cgroup_events(path) do
    with {:ok, data} <- Crunx.Cgroup.read(path, "cgroup.events") do
      {:ok, data |> String.split("\n") |> Enum.find("", &String.starts_with?(&1, "frozen"))}
    end
  end

  defp flush_output(id) do
    receive do
      {:crunx, ^id, {:output, _}} -> flush_output(id)
    after
      0 -> :ok
    end
  end
end
