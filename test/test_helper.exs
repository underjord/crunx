# Tests under test/integration run real containers. They need root and a
# kernel with namespaces, and are skipped (with a notice) otherwise. What the
# kernel lacks beyond that, such as cgroup controllers, is excluded by tag.
#
# The qemu test builds firmware and boots it in an emulator. That takes
# minutes, so it only runs when asked for: mix test --only qemu

excludes = Crunx.ContainerCase.excludes()

if :container in excludes do
  IO.puts("""
  Skipping container tests. This system can't run containers:
  #{Crunx.Requirements.missing() |> Enum.filter(& &1.required) |> Enum.map_join("\n", &"  #{&1.id}: #{&1.description} #{&1.detail}")}
  """)
end

ExUnit.start(exclude: [:qemu | excludes])
