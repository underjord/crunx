# Crunx

Run OCI containers from Elixir with [crun](https://github.com/containers/crun),
on Nerves devices and on ordinary Linux.

Crunx is a container runtime library. It ships a static `crun`, so there is
nothing to install on the target, and it runs each container as a supervised
Elixir process on a [MuonTrap](https://hexdocs.pm/muontrap) port, so a
container never outlives the code that started it.

It covers the fundamentals and stops there:

* **In:** building OCI runtime specs, running containers to completion or as
  long-lived supervised processes, `exec`, signals, graceful stop, output
  handling, cgroup v2 resource limits and statistics, pause and resume,
  cleanup after crashes, and a report of what a kernel is missing.
* **Not in, but with the hooks to add them:** pulling images and managing
  layers (`Crunx.Rootfs`), setting up networks (`Crunx.Network`, OCI hooks,
  joining namespaces) and generating seccomp profiles
  (`Crunx.Spec.seccomp/2` takes one you bring).

## Installation

```elixir
def deps do
  [
    {:crunx, "~> 0.1.0"}
  ]
end
```

Linux only. A precompiled `crun` is downloaded at compile time for x86_64,
aarch64, 32-bit ARM (ARMv6 and up) and riscv64, which covers the official
Nerves targets. No C compiler is needed.

Containers need root and a kernel with namespaces. Many Nerves systems have
what it takes out of the box and some don't: see [Running on
Nerves](guides/nerves.md) for the requirements, and check a device with

```elixir
IO.puts(Crunx.Requirements.report())
```

## Usage

A container needs a root filesystem (a directory) and a spec that says what
to run in it.

```elixir
spec = Crunx.Spec.new(args: ["/bin/sh", "-c", "echo hello from $(hostname)"], hostname: "box")

{:ok, {"hello from box\n", 0}} = Crunx.run(spec, rootfs: "/data/rootfs/alpine")
```

`Crunx.run/2` works like `System.cmd/3`. For anything long-running, start a
`Crunx.Container`. It's a process: supervise it, and the container lives and
dies with it.

```elixir
children = [
  {Crunx.Container,
   id: "sensor-bridge",
   spec:
     Crunx.Spec.new(args: ["/usr/bin/bridge", "--port", "8080"])
     |> Crunx.Spec.env("LOG_LEVEL", "info")
     |> Crunx.Spec.bind("/data/bridge", "/var/lib/bridge")
     |> Crunx.Spec.tmpfs("/tmp", size: "8m"),
   rootfs: "/data/rootfs/bridge",
   network: :host,
   limits: %{memory_max: 64 * 1024 * 1024, pids_max: 50},
   output: {:logger, :info}}
]

Supervisor.start_link(children, strategy: :one_for_one)
```

Or let Crunx supervise it and address it by ID:

```elixir
{:ok, _pid} = Crunx.start_container(id: "bridge", spec: spec, rootfs: "/data/rootfs/bridge")

{"PID   USER ...", 0} = Crunx.exec("bridge", ["ps"])
{:ok, %{"status" => "running", "pid" => 1234}} = Crunx.state("bridge")
Crunx.list()
#=> [{"bridge", #PID<0.250.0>}]

{:ok, exit_status} = Crunx.stop_container("bridge")
```

### Specs

`Crunx.Spec` builds the OCI `config.json` as a plain map. The defaults are
conservative: read-only root filesystem, own PID, mount, IPC, UTS and network
namespaces, three capabilities, `no_new_privileges`.

```elixir
Crunx.Spec.new(rootfs: "/data/rootfs/app", args: ["/app/bin/server"])
|> Crunx.Spec.user(1000, 1000)
|> Crunx.Spec.capabilities([:net_bind_service])
|> Crunx.Spec.bind("/data/app/config", "/etc/app", [:ro])
|> Crunx.Spec.device("/dev/ttyUSB0", "c", 188, 0)
|> Crunx.Spec.seccomp_file("/etc/crunx/seccomp.json")
|> Crunx.Spec.hook(:create_runtime, "/usr/bin/setup-veth", args: ["setup-veth", "br0"])
```

Anything the helpers don't cover is reachable with `Crunx.Spec.put/3` and
`Crunx.Spec.merge/2`.

### Resource limits

With cgroup v2 available, every container gets its own cgroup and `:limits`
are applied to it:

```elixir
{Crunx.Container,
 spec: spec,
 rootfs: rootfs,
 limits: %{memory_max: 128 * 1024 * 1024, cpu_max: {50_000, 100_000}, pids_max: 100}}
```

```elixir
{:ok, %{"memory.current" => bytes, "pids.current" => n}} = Crunx.Container.stats(pid)
:ok = Crunx.Container.update(pid, %{memory_max: 256 * 1024 * 1024})
:ok = Crunx.Container.pause(pid)
:ok = Crunx.Container.resume(pid)
```

See "Cgroup modes" in `Crunx.Container` for the alternatives.

### Images, networking and seccomp

These are deliberately left to you or to libraries on top, and each has a
defined place to plug in.

**Root filesystems.** Implement `Crunx.Rootfs` to turn an image reference
into a directory when a container starts and release it when it stops:

```elixir
{Crunx.Container, spec: spec, rootfs: {MyApp.OverlayRootfs, image: "alpine:3.22"}}
```

**Networking.** `network: :none` (the default: an empty network namespace)
and `network: :host` are built in. For anything else implement
`Crunx.Network`, which can make the container join a prepared namespace or
add hooks that wire up interfaces:

```elixir
{Crunx.Container, spec: spec, rootfs: rootfs, network: {MyApp.BridgeNetwork, bridge: "br0"}}
```

**Seccomp.** `Crunx.Spec.seccomp/2` takes an OCI seccomp profile as a map,
`Crunx.Spec.seccomp_file/2` reads one from JSON.

## How it works

```
your supervisor
└── Crunx.Container (GenServer)
    └── MuonTrap.Daemon
        └── port: muontrap ── crun run ── container init ── ...
                      └─ cgroup crunx/<id> (everything above is in it)
```

* **crun** is driven through its command line, the OCI runtime CLI. That is
  its stable interface. libcrun, the C library, makes no API promises, and
  an in-process NIF would put a container runtime's failure modes inside
  the BEAM.
* **`crun run`** stays in the foreground under a **MuonTrap** port. Its
  output and exit status are the container's.
* In the default cgroup mode MuonTrap creates the container's cgroup and
  crun is told to leave cgroups alone, so all of the container's processes
  are in a cgroup MuonTrap owns. When the port closes for any reason,
  including the BEAM being killed, MuonTrap kills that whole cgroup.
* `exec`, `kill`, `state` and friends are one-shot `crun` invocations
  (`Crunx.Runtime`).
* If the BEAM is killed, crun's bookkeeping for the containers it ran is
  left on disk. The `:crunx` application removes it on its next start
  (`Crunx.Reaper`).

Output is line-oriented, because that's how `MuonTrap.Daemon` delivers it. A
final line without a newline is dropped. `Crunx.run/2` returns raw bytes.

There is no interactive terminal or stdin support: MuonTrap ports are
one-way.

## Configuration

```elixir
config :crunx,
  # Use another crun instead of the bundled one
  crun_path: "/usr/bin/crun",
  # Where crun's state and generated bundles go. Default: /run/crunx
  state_dir: "/run/crunx",
  # crun's own log level: :error (default), :warning or :debug
  log_level: :error,
  # Mount and set up cgroup v2 at application start. Default: true
  setup_cgroups: true,
  # Remove containers left by a previous BEAM at application start. Default: true
  reap_on_start: true
```

## Building crun from source

Crunx builds crun 1.31 as a static executable together with the libraries it
links (json-c, libcap and libseccomp), from release tarballs pinned by
SHA-256 in the `Makefile`. You only get a source build if there's no
precompiled archive for your target or you ask for one:

```sh
CRUNX_BUILD=1 mix compile
```

That needs `make`, `cmake`, `gperf`, `python3`, `pkg-config`, `curl` or `wget`,
and a C compiler with a static libc. Cross-compiling works by setting `CC`,
which is what happens inside a Nerves project. Toolchains with musl
additionally need `argp-standalone`, which isn't handled: use the precompiled
executable there (it's static, so it runs on musl systems too).

Releasing: `scripts/precompile.sh` builds the archives for all targets (the
`precompile` workflow does this for a tag and attaches them to the GitHub
release), then `mix elixir_make.checksum --all` writes the `checksum.exs`
that goes into the Hex package.

## Testing

```sh
mix test               # unit tests; plus container tests when run as root
mix test --only qemu   # build firmware, boot qemu_aarch64, run the container tests on the device
```

The container tests in `test/integration` don't need an image. They bind
mount the host's own `/bin`, `/lib` and `/usr` into an empty root filesystem,
which works the same on a workstation and on a Nerves device. The qemu test
builds the firmware in `test/qemu`, which embeds those test files, runs them
at boot and reports on the console. It needs `qemu-system-aarch64`, `fwup`,
the `nerves_bootstrap` archive and the same Erlang/OTP major version as
`nerves_system_qemu_aarch64` (OTP 29 for 0.5.x).

## License

Apache-2.0. See [LICENSE.md](LICENSE.md).

The `crun` executable that Crunx builds and distributes is licensed under
GPL-2.0-or-later, and statically links json-c (MIT), libcap (BSD-3-Clause or
GPL-2.0) and libseccomp (LGPL-2.1). Crunx runs it as a separate program.
