defmodule Crunx.BundleTest do
  use ExUnit.Case, async: true

  alias Crunx.{Bundle, Spec}

  @moduletag :tmp_dir

  test "write/2 creates the directory and a config.json", %{tmp_dir: tmp} do
    dir = Path.join([tmp, "nested", "bundle"])
    spec = Spec.new(rootfs: "/images/x", args: ["true"])

    assert :ok = Bundle.write(dir, spec)
    assert Bundle.config_path(dir) == Path.join(dir, "config.json")
    assert {:ok, ^spec} = Bundle.read(dir)
    assert %File.Stat{mode: mode} = File.stat!(dir)
    assert Bitwise.band(mode, 0o777) == 0o700
  end

  test "write/2 refuses an invalid spec and writes nothing", %{tmp_dir: tmp} do
    dir = Path.join(tmp, "bundle")

    assert {:error, {:invalid_spec, [_]}} =
             Bundle.write(dir, Spec.put(Spec.new(), ["process", "args"], []))

    refute File.exists?(dir)
  end

  test "write/2 reports filesystem errors", %{tmp_dir: tmp} do
    file = Path.join(tmp, "file")
    File.write!(file, "")
    assert {:error, {:bundle, _, _}} = Bundle.write(Path.join(file, "bundle"), Spec.new())
  end

  test "rootfs_path/2 resolves relative paths against the bundle" do
    assert Bundle.rootfs_path("/b", Spec.new()) == "/b/rootfs"
    assert Bundle.rootfs_path("/b", Spec.new(rootfs: "/abs")) == "/abs"
  end

  test "delete/1 removes the bundle but never anything else in it", %{tmp_dir: tmp} do
    dir = Path.join(tmp, "bundle")
    :ok = Bundle.write(dir, Spec.new())
    assert :ok = Bundle.delete(dir)
    refute File.exists?(dir)

    :ok = Bundle.write(dir, Spec.new())
    File.mkdir_p!(Path.join(dir, "rootfs/etc"))
    assert :ok = Bundle.delete(dir)
    assert File.dir?(Path.join(dir, "rootfs/etc"))
    refute File.exists?(Bundle.config_path(dir))

    assert :ok = Bundle.delete(Path.join(tmp, "never-existed"))
  end
end
