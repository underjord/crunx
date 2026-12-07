defmodule Crunx.Integration.RuntimeTest do
  use Crunx.ContainerCase, async: false

  @moduletag :container

  # A private state directory, so that reaping here can't touch containers
  # of other tests.
  setup do
    state_dir = tmp_dir("state")
    rt = Runtime.new(state_dir: state_dir, cgroup_manager: :disabled)

    on_exit(fn ->
      Crunx.Reaper.reap(rt)
      File.rmdir(Runtime.bundles_dir(rt))
      File.rmdir(rt.root)
      File.rmdir(state_dir)
    end)

    {:ok, rt: rt}
  end

  defp bundle(rt, id, spec, rootfs) do
    dir = Path.join(Runtime.bundles_dir(rt), id)
    :ok = Crunx.Bundle.write(dir, Spec.rootfs(spec, rootfs))
    dir
  end

  test "version/1 and features/1", %{rt: rt} do
    assert {:ok, version} = Runtime.version(rt)
    assert version =~ ~r/^\d+\.\d+/
    assert {:ok, version} == Crunx.crun_version()

    assert {:ok, %{"ociVersionMax" => _, "linux" => %{"namespaces" => namespaces}}} =
             Runtime.features(rt)

    assert "pid" in namespaces
  end

  test "the bundled crun is a static executable" do
    path = Runtime.executable()
    assert %File.Stat{type: :regular, mode: mode} = File.stat!(path)
    assert Bitwise.band(mode, 0o111) != 0
    assert <<0x7F, "ELF", _::binary>> = File.read!(path)
  end

  test "create, start, state, list, kill and delete", %{rt: rt, rootfs: rootfs} do
    id = unique_id()
    dir = bundle(rt, id, sh("echo started; " <> until_term()), rootfs)
    log = Path.join(rt.state_dir, "#{id}.log")

    assert {:ok, []} = Runtime.list(rt)
    assert {:ok, :ok} = Runtime.create(rt, id, dir, output: log)
    assert {:ok, %{"status" => "created", "pid" => pid, "bundle" => ^dir}} = Runtime.state(rt, id)
    assert os_pid_alive?(pid)
    assert {:ok, [%{"id" => ^id, "status" => "created"}]} = Runtime.list(rt)

    # Nothing ran yet
    assert File.read!(log) == ""

    assert {:ok, :ok} = Runtime.start(rt, id)
    assert {:ok, %{"status" => "running"}} = Runtime.state(rt, id)
    wait_until(fn -> File.read!(log) =~ "ready" end, 30_000)
    assert File.read!(log) =~ "started"

    assert {"1\n", 0} = Runtime.exec(rt, id, ["sh", "-c", "echo 1"])

    assert {:error, %Crunx.Error{reason: :already_exists}} = Runtime.create(rt, id, dir)
    assert {:error, %Crunx.Error{}} = Runtime.delete(rt, id)

    assert {:ok, :ok} = Runtime.kill(rt, id, :term)
    wait_until(fn -> match?({:ok, %{"status" => "stopped"}}, Runtime.state(rt, id)) end, 30_000)
    assert {:ok, :ok} = Runtime.delete(rt, id)

    assert {:error, %Crunx.Error{reason: :not_found} = error} = Runtime.state(rt, id)
    assert Exception.message(error) =~ "crun state"
    assert {:ok, []} = Runtime.list(rt)

    File.rm!(log)
    Crunx.Bundle.delete(dir)
  end

  test "errors for containers that don't exist", %{rt: rt} do
    assert {:error, %Crunx.Error{reason: :not_found, status: status}} = Runtime.state(rt, "nope")
    assert status != 0
    assert {:error, %Crunx.Error{reason: :not_found}} = Runtime.kill(rt, "nope")
    assert {:error, %Crunx.Error{reason: :not_found}} = Runtime.start(rt, "nope")
    assert {:error, %Crunx.Error{reason: :not_found}} = Runtime.delete(rt, "nope")
    # Forcing makes a missing container a success
    assert {:ok, :ok} = Runtime.delete(rt, "nope", force: true)
    assert {_, status} = Runtime.exec(rt, "nope", ["true"])
    assert status != 0
  end

  test "a crun that can't be executed is an error", %{rt: rt} do
    rt = %{rt | crun: "/no/such/crun"}
    assert {:error, %Crunx.Error{status: nil, reason: :enoent}} = Runtime.version(rt)
  end

  test "exec/4 honors a timeout", %{rt: rt, rootfs: rootfs} do
    id = unique_id()
    dir = bundle(rt, id, sh(until_term()), rootfs)
    assert {:ok, :ok} = Runtime.create(rt, id, dir)
    assert {:ok, :ok} = Runtime.start(rt, id)

    assert {_, :timeout} = Runtime.exec(rt, id, ["sleep", "600"], timeout: 1_000)

    Runtime.delete(rt, id, force: true)
    Crunx.Bundle.delete(dir)
  end

  describe "Crunx.Reaper" do
    test "removes orphaned containers and bundles", %{rt: rt, rootfs: rootfs} do
      id = unique_id()
      dir = bundle(rt, id, sh(until_term()), rootfs)
      assert {:ok, :ok} = Runtime.create(rt, id, dir)
      assert {:ok, :ok} = Runtime.start(rt, id)
      {:ok, %{"pid" => pid}} = Runtime.state(rt, id)

      log = ExUnit.CaptureLog.capture_log(fn -> assert Crunx.Reaper.reap(rt) == [id] end)
      assert log =~ id

      wait_until(fn -> not os_pid_alive?(pid) end, 30_000)
      assert {:ok, []} = Runtime.list(rt)
      refute File.exists?(dir)
      assert Crunx.Reaper.reap(rt) == []
    end
  end
end
