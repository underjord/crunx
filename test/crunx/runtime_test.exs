defmodule Crunx.RuntimeTest do
  # Drives Crunx.Runtime against a stand-in for crun that records how it was
  # called. No containers, no root needed.
  use ExUnit.Case, async: true

  alias Crunx.{Error, Runtime}

  @moduletag :tmp_dir

  # A fake crun: appends its arguments to $dir/calls, prints $dir/stdout and
  # exits with the status in $dir/status.
  setup %{tmp_dir: dir} do
    crun = Path.join(dir, "crun")

    File.write!(crun, """
    #!/bin/sh
    dir="#{dir}"
    for arg in "$@"; do printf '%s\\n' "$arg" >> "$dir/calls"; done
    echo -- >> "$dir/calls"
    [ -f "$dir/stdout" ] && cat "$dir/stdout"
    [ -f "$dir/status" ] && exit "$(cat "$dir/status")"
    exit 0
    """)

    File.chmod!(crun, 0o755)
    rt = Runtime.new(crun_path: crun, state_dir: Path.join(dir, "state"))
    {:ok, rt: rt, dir: dir}
  end

  defp respond(dir, stdout, status \\ 0) do
    File.write!(Path.join(dir, "stdout"), stdout)
    File.write!(Path.join(dir, "status"), Integer.to_string(status))
  end

  defp calls(dir) do
    Path.join(dir, "calls")
    |> File.read!()
    |> String.split("\n--\n", trim: true)
    |> Enum.map(&String.split(&1, "\n", trim: true))
  end

  defp last_call(dir), do: dir |> calls() |> List.last()

  defp global(rt), do: ["--root", rt.root, "--log-level", "error", "--cgroup-manager", "cgroupfs"]

  describe "new/1" do
    test "derives crun's root from the state directory", %{rt: rt, dir: dir} do
      assert rt.state_dir == Path.join(dir, "state")
      assert rt.root == Path.join(dir, "state/root")
      assert Runtime.bundles_dir(rt) == Path.join(dir, "state/bundles")
      assert rt.log_level == :error
      assert rt.cgroup_manager == :cgroupfs
    end

    test "defaults to the bundled crun" do
      assert Runtime.new().crun == Application.app_dir(:crunx, "priv/crun")
      assert Runtime.executable() == Runtime.new().crun
    end

    test "rejects invalid options" do
      assert_raise ArgumentError, fn -> Runtime.new(log_level: :info) end
      assert_raise ArgumentError, fn -> Runtime.new(cgroup_manager: :systemd) end
    end

    test "global_args/1 reflects the configuration" do
      rt = Runtime.new(state_dir: "/s", log_level: :debug, cgroup_manager: :disabled)

      assert Runtime.global_args(rt) ==
               ~w(--root /s/root --log-level debug --cgroup-manager disabled)
    end
  end

  describe "run_args/4" do
    test "builds a foreground run", %{rt: rt} do
      assert Runtime.run_args(rt, "web", "/bundles/web") ==
               global(rt) ++ ~w(run --bundle /bundles/web web)
    end

    test "adds flags", %{rt: rt} do
      args =
        Runtime.run_args(rt, "web", "/b",
          no_pivot: true,
          keep: true,
          no_new_keyring: true,
          pid_file: "/p",
          config: "c.json"
        )

      assert Enum.drop(args, length(global(rt))) ==
               ~w(run --bundle /b --no-pivot --keep --no-new-keyring --pid-file /p --config c.json web)

      assert Runtime.run_args(rt, "web", "/b", no_pivot: false, keep: nil) ==
               global(rt) ++ ~w(run --bundle /b web)
    end

    test "rejects unknown options and invalid IDs", %{rt: rt} do
      assert_raise ArgumentError, fn -> Runtime.run_args(rt, "web", "/b", detach: true) end
      assert_raise ArgumentError, fn -> Runtime.run_args(rt, "../escape", "/b") end
    end
  end

  describe "validate_id!/1" do
    test "accepts what crun accepts" do
      for id <- ["a", "web-1", "a.b_c+d", "0abc", String.duplicate("a", 128)] do
        assert Runtime.validate_id!(id) == id
      end
    end

    test "rejects everything that could be a path or an option" do
      for id <- [
            "",
            "-rf",
            "--all",
            "a/b",
            "..",
            ".hidden",
            "a b",
            "a\n",
            "ö",
            :atom,
            nil,
            String.duplicate("a", 129)
          ] do
        assert_raise ArgumentError, fn -> Runtime.validate_id!(id) end
      end
    end
  end

  describe "signal_name/1" do
    test "normalizes names, atoms and numbers" do
      assert Runtime.signal_name("SIGTERM") == "SIGTERM"
      assert Runtime.signal_name("term") == "SIGTERM"
      assert Runtime.signal_name(:sigusr1) == "SIGUSR1"
      assert Runtime.signal_name(:kill) == "SIGKILL"
      assert Runtime.signal_name(9) == "9"
      assert Runtime.signal_name("15") == "15"
      assert Runtime.signal_name("RTMIN+3") == "SIGRTMIN+3"
    end

    test "rejects what isn't a signal" do
      assert_raise ArgumentError, fn -> Runtime.signal_name("--all") end
      assert_raise ArgumentError, fn -> Runtime.signal_name("TERM; reboot") end
      assert_raise FunctionClauseError, fn -> Runtime.signal_name(0) end
    end
  end

  describe "commands" do
    test "version/1", %{rt: rt, dir: dir} do
      respond(dir, "crun version 1.31\ncommit: abc\n+SECCOMP\n")
      assert {:ok, "1.31"} = Runtime.version(rt)
      assert last_call(dir) == ["--version"]

      respond(dir, "something else\n")
      assert {:error, %Error{}} = Runtime.version(rt)
    end

    test "features/1 decodes JSON", %{rt: rt, dir: dir} do
      respond(dir, ~s({"ociVersionMin": "1.0.0", "hooks": ["prestart"]}))
      assert {:ok, %{"ociVersionMin" => "1.0.0", "hooks" => ["prestart"]}} = Runtime.features(rt)
      assert last_call(dir) == global(rt) ++ ["features"]
    end

    test "state/2", %{rt: rt, dir: dir} do
      respond(dir, ~s({"id": "web", "status": "running", "pid": 42}))

      assert {:ok, %{"id" => "web", "status" => "running", "pid" => 42}} =
               Runtime.state(rt, "web")

      assert last_call(dir) == global(rt) ++ ["state", "web"]
    end

    test "state/2 with output that isn't JSON is an error", %{rt: rt, dir: dir} do
      respond(dir, "warning: something\n")
      assert {:error, %Error{status: 0, message: "warning: something"}} = Runtime.state(rt, "web")
    end

    test "list/1 returns nothing without asking crun when there is no state yet", %{
      rt: rt,
      dir: dir
    } do
      assert {:ok, []} = Runtime.list(rt)
      refute File.exists?(Path.join(dir, "calls"))
    end

    test "list/1", %{rt: rt, dir: dir} do
      File.mkdir_p!(rt.root)
      respond(dir, ~s([{"id": "a", "status": "running"}, {"id": "b", "status": "stopped"}]))
      assert {:ok, [%{"id" => "a"}, %{"id" => "b"}]} = Runtime.list(rt)
      assert last_call(dir) == global(rt) ++ ~w(list --format json)

      respond(dir, "null")
      assert {:ok, []} = Runtime.list(rt)
    end

    test "start/2, pause/2 and resume/2", %{rt: rt, dir: dir} do
      assert {:ok, :ok} = Runtime.start(rt, "web")
      assert last_call(dir) == global(rt) ++ ~w(start web)
      assert {:ok, :ok} = Runtime.pause(rt, "web")
      assert last_call(dir) == global(rt) ++ ~w(pause web)
      assert {:ok, :ok} = Runtime.resume(rt, "web")
      assert last_call(dir) == global(rt) ++ ~w(resume web)
    end

    test "kill/4", %{rt: rt, dir: dir} do
      assert {:ok, :ok} = Runtime.kill(rt, "web")
      assert last_call(dir) == global(rt) ++ ~w(kill web SIGTERM)
      assert {:ok, :ok} = Runtime.kill(rt, "web", :hup, all: true)
      assert last_call(dir) == global(rt) ++ ~w(kill --all web SIGHUP)
    end

    test "delete/3", %{rt: rt, dir: dir} do
      assert {:ok, :ok} = Runtime.delete(rt, "web")
      assert last_call(dir) == global(rt) ++ ~w(delete web)
      assert {:ok, :ok} = Runtime.delete(rt, "web", force: true)
      assert last_call(dir) == global(rt) ++ ~w(delete --force web)
    end

    test "ps/2", %{rt: rt, dir: dir} do
      respond(dir, "[10, 11]")
      assert {:ok, [10, 11]} = Runtime.ps(rt, "web")
      assert last_call(dir) == global(rt) ++ ~w(ps --format json web)
    end

    test "update/3 passes the resources as a file and removes it", %{rt: rt, dir: dir} do
      assert {:ok, :ok} = Runtime.update(rt, "web", %{"pids" => %{"limit" => 5}})
      assert [_, _, _, _, _, _, "update", "--resources", path, "web"] = last_call(dir)
      assert Path.dirname(path) == rt.state_dir
      refute File.exists?(path)
    end

    test "create/4 redirects the container's stdio", %{rt: rt, dir: dir} do
      out = Path.join(dir, "container.log")
      respond(dir, "from the container\n")

      assert {:ok, :ok} = Runtime.create(rt, "web", "/bundles/web", output: out, no_pivot: true)

      assert [
               _,
               _,
               _,
               _,
               _,
               _,
               "--log",
               "file:" <> log,
               "create",
               "--bundle",
               "/bundles/web",
               "--no-pivot",
               "web"
             ] = last_call(dir)

      refute File.exists?(log)
      assert File.read!(out) == "from the container\n"
      assert File.dir?(rt.root)
    end

    test "exec/4 passes options through and returns output and status", %{rt: rt, dir: dir} do
      respond(dir, "output\n", 3)

      assert {"output\n", 3} =
               Runtime.exec(rt, "web", ["ls", "-la"],
                 env: [{"A", "1"}],
                 cwd: "/srv",
                 user: "1000:1000",
                 cap: ["CAP_KILL"],
                 no_new_privs: true,
                 cgroup: "sub"
               )

      assert last_call(dir) ==
               global(rt) ++
                 ~w(exec --env A=1 --cwd /srv --user 1000:1000 --cap CAP_KILL --no-new-privs --cgroup sub web ls -la)

      assert_raise ArgumentError, fn -> Runtime.exec(rt, "web", ["ls"], tty: true) end
    end

    test "invalid IDs never reach crun", %{rt: rt, dir: dir} do
      for fun <- [
            &Runtime.state/2,
            &Runtime.start/2,
            &Runtime.pause/2,
            &Runtime.resume/2,
            &Runtime.ps/2
          ] do
        assert_raise ArgumentError, fn -> fun.(rt, "--help") end
      end

      assert_raise ArgumentError, fn -> Runtime.kill(rt, "-a", "KILL") end
      assert_raise ArgumentError, fn -> Runtime.delete(rt, "a/../b") end
      assert_raise ArgumentError, fn -> Runtime.exec(rt, "--", ["true"]) end
      assert_raise ArgumentError, fn -> Runtime.create(rt, "a b", "/b") end
      refute File.exists?(Path.join(dir, "calls"))
    end
  end

  describe "errors" do
    test "carry the command, status and message", %{rt: rt, dir: dir} do
      respond(dir, "something broke\n", 1)

      assert {:error,
              %Error{
                command: "start web",
                status: 1,
                message: "something broke",
                reason: :crun_failed
              } = e} = Runtime.start(rt, "web")

      assert Exception.message(e) == "crun start web exited with status 1: something broke"
    end

    test "are classified", %{rt: rt, dir: dir} do
      respond(dir, "error opening file `/run/crun/web/status`: No such file or directory\n", 1)
      assert {:error, %Error{reason: :not_found}} = Runtime.state(rt, "web")

      respond(dir, "container `web` does not exist\n", 1)
      assert {:error, %Error{reason: :not_found}} = Runtime.kill(rt, "web")

      respond(dir, "the container `web` is not running\n", 1)
      assert {:error, %Error{reason: :not_running}} = Runtime.pause(rt, "web")
    end

    test "a missing executable is an error, not an exception", %{rt: rt} do
      assert {:error, %Error{status: nil, reason: :enoent} = e} =
               Runtime.start(%{rt | crun: "/no/such/crun"}, "web")

      assert Exception.message(e) =~ "crun start web failed"
    end
  end
end
