defmodule Crunx.SpecTest do
  use ExUnit.Case, async: true

  alias Crunx.Spec

  doctest Crunx.Cgroup, only: [limit_file: 2]

  defp namespace_types(spec), do: Enum.map(spec["linux"]["namespaces"], & &1["type"])
  defp destinations(spec), do: Enum.map(spec["mounts"], & &1["destination"])

  describe "new/1" do
    test "is a valid spec with conservative defaults" do
      spec = Spec.new()

      assert :ok = Spec.validate(spec)
      assert spec["ociVersion"] =~ ~r/^1\./
      assert spec["process"]["args"] == ["sh"]
      assert spec["process"]["cwd"] == "/"
      assert spec["process"]["terminal"] == false
      assert spec["process"]["noNewPrivileges"] == true
      assert spec["process"]["user"] == %{"uid" => 0, "gid" => 0}
      assert spec["root"] == %{"path" => "rootfs", "readonly" => true}
      assert Enum.sort(namespace_types(spec)) == ~w(ipc mount network pid uts)
      assert destinations(spec) == ~w(/proc /dev /dev/pts /dev/shm /sys)
      refute Map.has_key?(spec["linux"], "seccomp")
      refute Map.has_key?(spec, "hostname")
    end

    test "has only string keys all the way down" do
      assert_string_keys(Spec.new(env: [A: "b"], hostname: "h"))
    end

    test "takes options" do
      spec =
        Spec.new(
          rootfs: "/images/x",
          args: ["/bin/app", "--flag"],
          env: %{"A" => "1"},
          cwd: "/srv",
          hostname: "box",
          readonly: false,
          terminal: true
        )

      assert spec["root"] == %{"path" => "/images/x", "readonly" => false}
      assert spec["process"]["args"] == ["/bin/app", "--flag"]
      assert "A=1" in spec["process"]["env"]
      assert Enum.any?(spec["process"]["env"], &String.starts_with?(&1, "PATH="))
      assert spec["process"]["cwd"] == "/srv"
      assert spec["process"]["terminal"] == true
      assert spec["hostname"] == "box"
    end

    test "grants the same capabilities in all sets" do
      caps = Spec.new()["process"]["capabilities"]
      assert Map.keys(caps) |> Enum.sort() == ~w(ambient bounding effective inheritable permitted)

      assert caps |> Map.values() |> Enum.uniq() == [
               ~w(CAP_AUDIT_WRITE CAP_KILL CAP_NET_BIND_SERVICE)
             ]
    end
  end

  describe "process" do
    test "args/2" do
      assert Spec.args(Spec.new(), ["a", "b"])["process"]["args"] == ["a", "b"]
      assert_raise ArgumentError, fn -> Spec.args(Spec.new(), ["ok", :not_ok]) end
      assert_raise ArgumentError, fn -> Spec.args(Spec.new(), ["nul\0byte"]) end
    end

    test "env/3 replaces earlier values" do
      spec = Spec.new() |> Spec.env("A", "1") |> Spec.env(:B, 2) |> Spec.env("A", "3")
      env = spec["process"]["env"]
      assert "A=3" in env
      assert "B=2" in env
      refute "A=1" in env
      assert Enum.count(env, &String.starts_with?(&1, "A=")) == 1
    end

    test "env/3 doesn't confuse names that share a prefix" do
      env = (Spec.new() |> Spec.env("AB", "1") |> Spec.env("A", "2"))["process"]["env"]
      assert "AB=1" in env
      assert "A=2" in env
    end

    test "env/3 can replace PATH" do
      env = (Spec.new() |> Spec.env("PATH", "/bin"))["process"]["env"]
      assert Enum.filter(env, &String.starts_with?(&1, "PATH=")) == ["PATH=/bin"]
    end

    test "env/2 takes maps and keyword lists" do
      assert "A=1" in Spec.env(Spec.new(), %{"A" => "1"})["process"]["env"]
      assert "A=1" in Spec.env(Spec.new(), A: "1")["process"]["env"]
    end

    test "env/3 rejects invalid names" do
      assert_raise ArgumentError, fn -> Spec.env(Spec.new(), "A=B", "1") end
      assert_raise ArgumentError, fn -> Spec.env(Spec.new(), "", "1") end
      assert_raise ArgumentError, fn -> Spec.env(Spec.new(), "A", "nul\0") end
    end

    test "cwd/2 must be absolute" do
      assert Spec.cwd(Spec.new(), "/srv")["process"]["cwd"] == "/srv"
      assert_raise ArgumentError, fn -> Spec.cwd(Spec.new(), "srv") end
    end

    test "user/4" do
      assert Spec.user(Spec.new(), 1000, 1001)["process"]["user"] == %{
               "uid" => 1000,
               "gid" => 1001
             }

      assert Spec.user(Spec.new(), 1, 2, additional_gids: [5, 6], umask: 0o027)["process"]["user"] ==
               %{"uid" => 1, "gid" => 2, "additionalGids" => [5, 6], "umask" => 0o027}
    end

    test "terminal/2, no_new_privileges/2 and oom_score_adj/2" do
      spec =
        Spec.new()
        |> Spec.terminal(true)
        |> Spec.no_new_privileges(false)
        |> Spec.oom_score_adj(-500)

      assert spec["process"]["terminal"] == true
      assert spec["process"]["noNewPrivileges"] == false
      assert spec["process"]["oomScoreAdj"] == -500
      assert_raise FunctionClauseError, fn -> Spec.oom_score_adj(Spec.new(), 1001) end
    end

    test "rlimit/4 replaces a limit of the same type" do
      spec =
        Spec.new() |> Spec.rlimit("RLIMIT_NOFILE", 4096) |> Spec.rlimit("RLIMIT_NPROC", 10, 20)

      assert spec["process"]["rlimits"] == [
               %{"type" => "RLIMIT_NOFILE", "soft" => 4096, "hard" => 4096},
               %{"type" => "RLIMIT_NPROC", "soft" => 10, "hard" => 20}
             ]
    end

    test "capabilities/2 sets all sets and normalizes names" do
      caps =
        Spec.capabilities(Spec.new(), [:net_admin, "CAP_KILL", "sys_time", :net_admin])["process"][
          "capabilities"
        ]

      assert caps["effective"] == ~w(CAP_NET_ADMIN CAP_KILL CAP_SYS_TIME)
      assert caps["bounding"] == caps["effective"]
      assert caps["ambient"] == caps["effective"]
    end

    test "capabilities/2 with :none drops everything" do
      caps = Spec.capabilities(Spec.new(), :none)["process"]["capabilities"]
      assert caps |> Map.values() |> Enum.uniq() == [[]]
    end

    test "capabilities/2 rejects garbage" do
      assert_raise ArgumentError, fn -> Spec.capabilities(Spec.new(), ["CAP_NET ADMIN"]) end
    end

    test "add_capability/2 and drop_capability/2" do
      spec = Spec.new() |> Spec.add_capability(:sys_admin) |> Spec.add_capability(:sys_admin)

      assert Enum.count(spec["process"]["capabilities"]["permitted"], &(&1 == "CAP_SYS_ADMIN")) ==
               1

      spec = Spec.drop_capability(spec, "kill")
      refute "CAP_KILL" in spec["process"]["capabilities"]["bounding"]
      assert "CAP_SYS_ADMIN" in spec["process"]["capabilities"]["bounding"]
    end

    test "apparmor_profile/2 and selinux_label/2" do
      spec =
        Spec.new()
        |> Spec.apparmor_profile("docker-default")
        |> Spec.selinux_label("system_u:system_r:container_t:s0")

      assert spec["process"]["apparmorProfile"] == "docker-default"
      assert spec["process"]["selinuxLabel"] =~ "container_t"
    end
  end

  describe "root filesystem and mounts" do
    test "rootfs/3 and readonly_rootfs/2" do
      assert Spec.rootfs(Spec.new(), "/r")["root"] == %{"path" => "/r", "readonly" => true}

      assert Spec.rootfs(Spec.new(), "/r", readonly: false)["root"] == %{
               "path" => "/r",
               "readonly" => false
             }

      assert Spec.readonly_rootfs(Spec.new(), false)["root"]["readonly"] == false
    end

    test "rootfs_propagation/2" do
      assert Spec.rootfs_propagation(Spec.new(), "private")["linux"]["rootfsPropagation"] ==
               "private"

      assert_raise FunctionClauseError, fn -> Spec.rootfs_propagation(Spec.new(), "bogus") end
    end

    test "hostname/2" do
      assert Spec.hostname(Spec.new(), "box")["hostname"] == "box"
    end

    test "bind/4 appends in order and always uses rbind" do
      spec = Spec.new() |> Spec.bind("/a", "/mnt/a") |> Spec.bind("/b", "/mnt/b", [:ro, "nosuid"])

      assert [a, b] = Enum.take(spec["mounts"], -2)

      assert a == %{
               "destination" => "/mnt/a",
               "type" => "bind",
               "source" => "/a",
               "options" => ["rbind"]
             }

      assert b["options"] == ["rbind", "ro", "nosuid"]
    end

    test "a mount for the same destination replaces the earlier one" do
      spec = Spec.new() |> Spec.bind("/a", "/mnt") |> Spec.bind("/b", "/mnt")
      assert [%{"source" => "/b"}] = Enum.filter(spec["mounts"], &(&1["destination"] == "/mnt"))
    end

    test "bind/4 needs absolute paths" do
      assert_raise FunctionClauseError, fn -> Spec.bind(Spec.new(), "relative", "/mnt") end
      assert_raise ArgumentError, fn -> Spec.bind(Spec.new(), "/a", "relative") end
    end

    test "tmpfs/3" do
      mount = Spec.tmpfs(Spec.new(), "/tmp", size: "16m", mode: "1777")["mounts"] |> List.last()
      assert mount["type"] == "tmpfs"
      assert mount["destination"] == "/tmp"
      assert Enum.sort(mount["options"]) == ~w(mode=1777 nodev nosuid size=16m)

      assert (Spec.tmpfs(Spec.new(), "/run", options: [:noexec])["mounts"]
              |> List.last())["options"] == ["noexec"]
    end

    test "unmount/2" do
      spec = Spec.unmount(Spec.new(), "/dev/shm")
      refute "/dev/shm" in destinations(spec)
      assert "/dev" in destinations(spec)
    end

    test "mqueue_mount/1 and cgroup_mount/1" do
      spec = Spec.new() |> Spec.mqueue_mount() |> Spec.cgroup_mount()
      assert "/dev/mqueue" in destinations(spec)
      assert "/sys/fs/cgroup" in destinations(spec)
      assert "cgroup" in namespace_types(spec)
    end

    test "masked_paths/2 and readonly_paths/2" do
      spec = Spec.new() |> Spec.masked_paths(["/proc/kcore"]) |> Spec.readonly_paths([])
      assert spec["linux"]["maskedPaths"] == ["/proc/kcore"]
      assert spec["linux"]["readonlyPaths"] == []
    end
  end

  describe "namespaces" do
    test "namespace/3 adds, replaces and joins" do
      spec =
        Spec.new() |> Spec.namespace(:cgroup) |> Spec.namespace(:network, "/var/run/netns/blue")

      assert %{"type" => "cgroup"} in spec["linux"]["namespaces"]

      assert %{"type" => "network", "path" => "/var/run/netns/blue"} in spec["linux"][
               "namespaces"
             ]

      assert Enum.count(namespace_types(spec), &(&1 == "network")) == 1
    end

    test "share_namespace/2 removes" do
      spec = Spec.share_namespace(Spec.new(), :network)
      refute "network" in namespace_types(spec)
      assert :network not in Spec.namespaces(spec)
      assert :pid in Spec.namespaces(spec)
    end

    test "unknown namespaces raise" do
      assert_raise ArgumentError, fn -> Spec.namespace(Spec.new(), :net) end
      assert_raise ArgumentError, fn -> Spec.share_namespace(Spec.new(), :bogus) end
    end

    test "id_mappings/3 adds the user namespace" do
      spec = Spec.id_mappings(Spec.new(), [{0, 100_000, 65_536}], [{0, 200_000, 65_536}])
      assert :user in Spec.namespaces(spec)

      assert spec["linux"]["uidMappings"] == [
               %{"containerID" => 0, "hostID" => 100_000, "size" => 65_536}
             ]

      assert spec["linux"]["gidMappings"] == [
               %{"containerID" => 0, "hostID" => 200_000, "size" => 65_536}
             ]

      assert :ok = Spec.validate(spec)
    end

    test "sysctl/3" do
      spec =
        Spec.new()
        |> Spec.sysctl("net.ipv4.ip_forward", 1)
        |> Spec.sysctl("kernel.domainname", "x")

      assert spec["linux"]["sysctl"] == %{
               "net.ipv4.ip_forward" => "1",
               "kernel.domainname" => "x"
             }
    end
  end

  describe "devices, cgroups, seccomp, hooks and annotations" do
    test "device/6 adds the node and the cgroup rule" do
      spec = Spec.device(Spec.new(), "/dev/ttyUSB0", "c", 188, 0, gid: 20, access: "rw")

      assert spec["linux"]["devices"] == [
               %{
                 "path" => "/dev/ttyUSB0",
                 "type" => "c",
                 "major" => 188,
                 "minor" => 0,
                 "fileMode" => 0o660,
                 "uid" => 0,
                 "gid" => 20
               }
             ]

      assert spec["linux"]["resources"]["devices"] == [
               %{"allow" => true, "type" => "c", "major" => 188, "minor" => 0, "access" => "rw"}
             ]
    end

    test "resources/2 deep merges and stringifies keys" do
      spec =
        Spec.new()
        |> Spec.resources(%{memory: %{limit: 1024}})
        |> Spec.resources(%{"memory" => %{"swap" => 2048}, "pids" => %{"limit" => 10}})

      assert spec["linux"]["resources"] == %{
               "memory" => %{"limit" => 1024, "swap" => 2048},
               "pids" => %{"limit" => 10}
             }
    end

    test "cgroups_path/2" do
      assert Spec.cgroups_path(Spec.new(), "/apps/web")["linux"]["cgroupsPath"] == "/apps/web"
    end

    test "seccomp/2 sets and removes a profile" do
      profile = %{
        defaultAction: "SCMP_ACT_ERRNO",
        syscalls: [%{names: ["read"], action: "SCMP_ACT_ALLOW"}]
      }

      spec = Spec.seccomp(Spec.new(), profile)

      assert spec["linux"]["seccomp"] == %{
               "defaultAction" => "SCMP_ACT_ERRNO",
               "syscalls" => [%{"names" => ["read"], "action" => "SCMP_ACT_ALLOW"}]
             }

      refute Map.has_key?(Spec.seccomp(spec, nil)["linux"], "seccomp")
      assert_raise ArgumentError, fn -> Spec.seccomp(Spec.new(), %{"syscalls" => []}) end
    end

    @tag :tmp_dir
    test "seccomp_file/2 loads a profile from disk", %{tmp_dir: dir} do
      path = Path.join(dir, "seccomp.json")

      File.write!(
        path,
        ~s({"defaultAction": "SCMP_ACT_ALLOW", "architectures": ["SCMP_ARCH_AARCH64"]})
      )

      assert Spec.seccomp_file(Spec.new(), path)["linux"]["seccomp"] ==
               %{"defaultAction" => "SCMP_ACT_ALLOW", "architectures" => ["SCMP_ARCH_AARCH64"]}
    end

    test "hook/4 appends hooks per stage" do
      spec =
        Spec.new()
        |> Spec.hook(:create_runtime, "/usr/bin/netup",
          args: ["netup", "eth0"],
          env: ["A=1"],
          timeout: 5
        )
        |> Spec.hook(:create_runtime, "/usr/bin/second")
        |> Spec.hook(:poststop, "/usr/bin/netdown")

      assert spec["hooks"]["createRuntime"] == [
               %{
                 "path" => "/usr/bin/netup",
                 "args" => ["netup", "eth0"],
                 "env" => ["A=1"],
                 "timeout" => 5
               },
               %{"path" => "/usr/bin/second"}
             ]

      assert spec["hooks"]["poststop"] == [%{"path" => "/usr/bin/netdown"}]
      assert_raise ArgumentError, fn -> Spec.hook(Spec.new(), :bogus, "/bin/true") end
      assert_raise FunctionClauseError, fn -> Spec.hook(Spec.new(), :poststop, "relative") end
    end

    test "annotation/3" do
      assert Spec.annotation(Spec.new(), "com.example.role", :web)["annotations"] == %{
               "com.example.role" => "web"
             }
    end
  end

  describe "generic access" do
    test "put/3, get/3, update/4 and delete/2" do
      spec = Spec.put(Spec.new(), ["linux", "intelRdt", "closID"], "guaranteed")
      assert Spec.get(spec, ["linux", "intelRdt", "closID"]) == "guaranteed"
      assert Spec.get(spec, ["linux", "nope", "deeper"]) == nil
      assert Spec.get(spec, ["linux", "nope"], :default) == :default

      spec = Spec.update(spec, ["annotations", "count"], 0, &(&1 + 1))
      assert Spec.get(spec, ["annotations", "count"]) == 1

      spec = Spec.delete(spec, ["linux", "intelRdt", "closID"])
      assert Spec.get(spec, ["linux", "intelRdt"]) == %{}
      assert Spec.delete(spec, ["no", "such", "path"]) == spec
    end

    test "put/3 refuses to descend into a non-map" do
      assert_raise ArgumentError, fn -> Spec.put(Spec.new(), ["ociVersion", "x"], 1) end
    end

    test "merge/2 deep merges maps and replaces lists" do
      spec =
        Spec.merge(Spec.new(), %{
          process: %{args: ["new"], user: %{uid: 5}},
          linux: %{sysctl: %{"a.b" => "1"}}
        })

      assert spec["process"]["args"] == ["new"]
      assert spec["process"]["user"] == %{"uid" => 5, "gid" => 0}
      assert spec["process"]["cwd"] == "/"
      assert spec["linux"]["sysctl"] == %{"a.b" => "1"}
      assert is_list(spec["linux"]["namespaces"])
    end
  end

  describe "encoding" do
    test "to_json/1 and from_json/1 round trip" do
      spec =
        Spec.new(hostname: "x")
        |> Spec.bind("/a", "/b")
        |> Spec.env("K", ~s(quote " and \\ slash))

      json = Spec.to_json(spec)
      assert is_binary(json)
      assert {:ok, ^spec} = Spec.from_json(json)
    end

    test "from_json/1 errors" do
      assert {:error, {:not_an_object, [1]}} = Spec.from_json("[1]")
      assert {:error, _} = Spec.from_json("{nope")
    end

    @tag :tmp_dir
    test "read/1", %{tmp_dir: dir} do
      path = Path.join(dir, "config.json")
      File.write!(path, Spec.to_json(Spec.new()))
      assert {:ok, spec} = Spec.read(path)
      assert spec == Spec.new()
      assert {:error, :enoent} = Spec.read(Path.join(dir, "missing.json"))
    end
  end

  describe "validate/1" do
    test "reports what's wrong" do
      assert {:error, errors} =
               Spec.new()
               |> Spec.put(["process", "args"], [])
               |> Spec.put(["process", "cwd"], "relative")
               |> Spec.delete(["root", "path"])
               |> Spec.delete(["ociVersion"])
               |> Spec.validate()

      assert length(errors) == 4
      assert Enum.any?(errors, &(&1 =~ "process.args"))
      assert Enum.any?(errors, &(&1 =~ "process.cwd"))
      assert Enum.any?(errors, &(&1 =~ "root.path"))
      assert Enum.any?(errors, &(&1 =~ "ociVersion"))
    end

    test "hostname needs the uts namespace" do
      spec = Spec.new(hostname: "x") |> Spec.share_namespace(:uts)
      assert {:error, [message]} = Spec.validate(spec)
      assert message =~ "uts"
    end

    test "ID mappings need the user namespace" do
      spec = Spec.id_mappings(Spec.new(), [{0, 1, 1}], [{0, 1, 1}]) |> Spec.share_namespace(:user)
      assert {:error, [message]} = Spec.validate(spec)
      assert message =~ "user namespace"
    end

    test "mounts need an absolute destination" do
      spec =
        Spec.update(
          Spec.new(),
          ["mounts"],
          [],
          &[%{"destination" => "rel", "type" => "tmpfs"} | &1]
        )

      assert {:error, [message]} = Spec.validate(spec)
      assert message =~ "mount"
    end
  end

  defp assert_string_keys(%{} = map) do
    for {k, v} <- map do
      assert is_binary(k), "#{inspect(k)} is not a string key"
      assert_string_keys(v)
    end
  end

  defp assert_string_keys(list) when is_list(list), do: Enum.each(list, &assert_string_keys/1)
  defp assert_string_keys(_other), do: :ok
end
