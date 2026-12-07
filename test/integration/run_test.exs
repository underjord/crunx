defmodule Crunx.Integration.RunTest do
  use Crunx.ContainerCase, async: false

  @moduletag :container

  describe "Crunx.run/2" do
    test "returns output and exit status", %{rootfs: rootfs} do
      assert {:ok, {"hello\n", 0}} = Crunx.run(sh("echo hello"), rootfs: rootfs)
    end

    test "returns a non-zero exit status", %{rootfs: rootfs} do
      assert {:ok, {"bye\n", 3}} = Crunx.run(sh("echo bye; exit 3"), rootfs: rootfs)
    end

    test "captures stderr unless told not to", %{rootfs: rootfs} do
      assert {:ok, {"oops\n", 0}} = Crunx.run(sh("echo oops >&2"), rootfs: rootfs)
    end

    test "collects into a collectable", %{rootfs: rootfs} do
      assert {:ok, {chunks, 0}} = Crunx.run(sh("echo a; echo b"), rootfs: rootfs, into: [])
      assert Enum.join(chunks) == "a\nb\n"
    end

    test "sets environment, working directory and hostname", %{rootfs: rootfs} do
      spec =
        sh("echo $GREETING; pwd; cat /proc/sys/kernel/hostname",
          hostname: "crunx-test",
          cwd: "/proc"
        )
        |> Spec.env("GREETING", "hi there")

      assert {:ok, {"hi there\n/proc\ncrunx-test\n", 0}} = Crunx.run(spec, rootfs: rootfs)
    end

    test "the command is PID 1 in its own PID namespace", %{rootfs: rootfs} do
      assert {:ok, {"1\n", 0}} = Crunx.run(sh("echo $$"), rootfs: rootfs)
    end

    test "the root filesystem is read-only by default", %{rootfs: rootfs} do
      assert {:ok, {output, status}} = Crunx.run(sh("echo x > /file"), rootfs: rootfs)
      assert status != 0
      assert output =~ "Read-only"
      refute File.exists?(Path.join(rootfs, "file"))
    end

    test "a tmpfs is writable", %{rootfs: rootfs} do
      spec = sh("echo data > /tmp/file && cat /tmp/file") |> Spec.tmpfs("/tmp", size: "1m")
      assert {:ok, {"data\n", 0}} = Crunx.run(spec, rootfs: rootfs)
    end

    test "bind mounts share a host directory", %{rootfs: rootfs} do
      dir = tmp_dir("bind")
      File.write!(Path.join(dir, "in"), "from host\n")
      spec = sh("cat /data/in; echo from container > /data/out") |> Spec.bind(dir, "/data")

      assert {:ok, {"from host\n", 0}} = Crunx.run(spec, rootfs: rootfs)
      assert File.read!(Path.join(dir, "out")) == "from container\n"

      File.rm!(Path.join(dir, "in"))
      File.rm!(Path.join(dir, "out"))
      File.rmdir!(dir)
    end

    test "read-only bind mounts can't be written", %{rootfs: rootfs} do
      dir = tmp_dir("bind-ro")
      spec = sh("echo x > /data/out") |> Spec.bind(dir, "/data", [:ro])

      assert {:ok, {_, status}} = Crunx.run(spec, rootfs: rootfs)
      assert status != 0
      assert File.ls!(dir) == []
      File.rmdir!(dir)
    end

    test "runs as another user", %{rootfs: rootfs} do
      spec = sh("grep -E '^(Uid|Gid):' /proc/self/status") |> Spec.user(1234, 5678)
      assert {:ok, {output, 0}} = Crunx.run(spec, rootfs: rootfs)
      assert output =~ ~r/Uid:\s+1234\s+1234/
      assert output =~ ~r/Gid:\s+5678\s+5678/
    end

    test "capabilities are limited to what the spec grants", %{rootfs: rootfs} do
      script = "grep CapEff /proc/self/status"

      assert {:ok, {none, 0}} = Crunx.run(sh(script) |> Spec.capabilities(:none), rootfs: rootfs)
      assert none =~ ~r/CapEff:\s+0000000000000000/

      # CAP_KILL is bit 5
      assert {:ok, {kill, 0}} =
               Crunx.run(sh(script) |> Spec.capabilities([:kill]), rootfs: rootfs)

      assert kill =~ ~r/CapEff:\s+0000000000000020/
    end

    test "kills the container after the timeout", %{rootfs: rootfs} do
      id = unique_id()

      assert {:ok, {"started\n", :timeout}} =
               Crunx.run(sh("echo started; sleep 600"), rootfs: rootfs, id: id, timeout: 3_000)

      rt = Runtime.new()
      wait_until(fn -> match?({:error, %{reason: :not_found}}, Runtime.state(rt, id)) end)
      refute File.exists?(Path.join(Runtime.bundles_dir(rt), id))
    end

    test "a command that doesn't exist is a failed run with crun's message", %{rootfs: rootfs} do
      assert {:ok, {output, status}} = Crunx.run(spec(["/bin/no-such-command"]), rootfs: rootfs)
      assert status != 0
      assert output =~ "no-such-command"
    end

    test "a missing root filesystem is an error" do
      assert {:error, {:rootfs, {:rootfs_not_found, "/no/such/rootfs"}}} =
               Crunx.run(sh("true"), rootfs: "/no/such/rootfs")
    end

    test "an invalid spec is an error", %{rootfs: rootfs} do
      assert {:error, {:invalid_spec, [_ | _]}} =
               Crunx.run(Spec.put(sh("true"), ["process", "args"], []), rootfs: rootfs)
    end

    test "leaves nothing behind", %{rootfs: rootfs} do
      id = unique_id()
      assert {:ok, {_, 0}} = Crunx.run(sh("true"), rootfs: rootfs, id: id)

      rt = Runtime.new()
      assert {:ok, list} = Runtime.list(rt)
      refute Enum.any?(list, &(&1["id"] == id))
      refute File.exists?(Path.join(Runtime.bundles_dir(rt), id))
      refute File.exists?(Path.join([Crunx.Cgroup.root(), "crunx", id]))
    end
  end

  describe "networking" do
    @describetag :network_namespace

    # Besides lo, the kernel puts its fallback tunnel devices in every new
    # network namespace if those drivers are built in. Nerves kernels tend
    # to have sit0.
    @fallback_devices ~w(lo sit0 tunl0 gre0 gretap0 erspan0 ip_vti0 ip6_vti0 ip6tnl0 ip6gre0)

    defp interfaces(output) do
      output |> String.split() |> Enum.map(&Path.basename/1) |> Enum.sort()
    end

    defp host_interfaces(),
      do: "/sys/class/net/*" |> Path.wildcard() |> Enum.join(" ") |> interfaces()

    test "by default the container has its own, empty network namespace", %{rootfs: rootfs} do
      for opts <- [[], [network: :none]] do
        assert {:ok, {output, 0}} =
                 Crunx.run(sh("echo /sys/class/net/*"), [rootfs: rootfs] ++ opts)

        inside = interfaces(output)
        assert "lo" in inside
        assert inside -- @fallback_devices == []
      end
    end

    test "network: :host shares the host's interfaces", %{rootfs: rootfs} do
      assert {:ok, {output, 0}} =
               Crunx.run(sh("echo /sys/class/net/*"), rootfs: rootfs, network: :host)

      assert interfaces(output) == host_interfaces()
    end

    test "joins an existing network namespace", %{rootfs: rootfs} do
      # The one namespace that is sure to exist is the host's
      assert {:ok, {output, 0}} =
               Crunx.run(sh("echo /sys/class/net/*"),
                 rootfs: rootfs,
                 network: {Crunx.Network.Namespace, "/proc/1/ns/net"}
               )

      assert interfaces(output) == host_interfaces()
    end

    test "a network namespace that doesn't exist is an error", %{rootfs: rootfs} do
      assert {:error, {:network, {:netns_not_found, "/no/such/ns"}}} =
               Crunx.run(sh("true"),
                 rootfs: rootfs,
                 network: {Crunx.Network.Namespace, "/no/such/ns"}
               )
    end
  end

  describe "seccomp" do
    @describetag :seccomp

    test "a profile is applied", %{rootfs: rootfs} do
      profile = %{
        "defaultAction" => "SCMP_ACT_ALLOW",
        "syscalls" => [
          %{"names" => ["mkdir", "mkdirat"], "action" => "SCMP_ACT_ERRNO", "errnoRet" => 1}
        ]
      }

      spec = sh("mkdir /tmp/dir") |> Spec.tmpfs("/tmp")

      assert {:ok, {_, 0}} = Crunx.run(spec, rootfs: rootfs)

      assert {:ok, {output, status}} = Crunx.run(Spec.seccomp(spec, profile), rootfs: rootfs)
      assert status != 0
      assert output =~ "not permitted"
    end
  end

  describe "hooks" do
    test "createRuntime and poststop hooks run on the host with the container state", %{
      rootfs: rootfs
    } do
      dir = tmp_dir("hooks")
      id = unique_id()

      spec =
        sh("true")
        |> Spec.hook(:create_runtime, "/bin/sh", args: ["sh", "-c", "cat > #{dir}/create.json"])
        |> Spec.hook(:poststop, "/bin/sh", args: ["sh", "-c", "cat > #{dir}/poststop.json"])

      assert {:ok, {_, 0}} = Crunx.run(spec, rootfs: rootfs, id: id)

      assert %{"id" => ^id, "pid" => pid, "status" => "created"} =
               dir |> Path.join("create.json") |> File.read!() |> JSON.decode!()

      assert is_integer(pid) and pid > 1

      assert %{"id" => ^id, "status" => "stopped"} =
               dir |> Path.join("poststop.json") |> File.read!() |> JSON.decode!()

      File.rm!(Path.join(dir, "create.json"))
      File.rm!(Path.join(dir, "poststop.json"))
      File.rmdir!(dir)
    end
  end

  describe "providers" do
    defmodule Rootfs do
      @behaviour Crunx.Rootfs
      def prepare(id, {pid, path}) do
        send(pid, {:rootfs_prepare, id})
        {:ok, path, pid}
      end

      def release(id, pid), do: send(pid, {:rootfs_release, id})
    end

    defmodule Network do
      @behaviour Crunx.Network
      def configure(spec, id, pid) do
        send(pid, {:network_configure, id})
        {:ok, Crunx.Spec.env(spec, "FROM_NETWORK", "yes"), pid}
      end

      def release(id, pid), do: send(pid, {:network_release, id})
    end

    defmodule FailingRootfs do
      @behaviour Crunx.Rootfs
      def prepare(_id, _arg), do: {:error, :no_image}
      def release(_id, _state), do: :ok
    end

    test "rootfs and network providers are prepared and released", %{rootfs: rootfs} do
      id = unique_id()

      assert {:ok, {"yes\n", 0}} =
               Crunx.run(sh("echo $FROM_NETWORK"),
                 id: id,
                 rootfs: {Rootfs, {self(), rootfs}},
                 network: {Network, self()}
               )

      assert_received {:rootfs_prepare, ^id}
      assert_received {:network_configure, ^id}
      assert_received {:network_release, ^id}
      assert_received {:rootfs_release, ^id}
    end

    test "a failing rootfs provider is an error" do
      assert {:error, {:rootfs, :no_image}} = Crunx.run(sh("true"), rootfs: {FailingRootfs, nil})
    end

    test "the rootfs is released when the network provider fails", %{rootfs: rootfs} do
      id = unique_id()

      assert {:error, {:network, _}} =
               Crunx.run(sh("true"),
                 id: id,
                 rootfs: {Rootfs, {self(), rootfs}},
                 network: {Crunx.Network.Namespace, "/no/such/ns"}
               )

      assert_received {:rootfs_release, ^id}
    end
  end
end
