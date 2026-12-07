# Running on Nerves

Crunx brings its own `crun` and needs nothing installed in the root
filesystem. What it does need is a kernel that can do what containers are
made of. This page lists those requirements and how the official Nerves
systems measure up.

To see where a device stands, ask it:

```elixir
iex> IO.puts(Crunx.Requirements.report())
[ok]       crun: crun executable - crun 1.31 at /srv/erlang/lib/crunx-0.1.0/priv/crun
[ok]       pid_namespace: PID namespaces (CONFIG_PID_NS)
[missing]  user_namespace: user namespaces (CONFIG_USER_NS) - no UID/GID mappings; ...
...
```

`[MISSING]` in capitals means no container can run. Lower-case `[missing]`
means a feature is unavailable and says which. The checks probe the running
kernel, so they work without `CONFIG_IKCONFIG`.

## What Crunx needs

### Required

| Requirement | Kernel option | Notes |
| --- | --- | --- |
| Mount, PID, UTS and IPC namespaces | `CONFIG_NAMESPACES`, `CONFIG_PID_NS`, `CONFIG_UTS_NS`, `CONFIG_IPC_NS` | `CONFIG_NAMESPACES` defaults to off when `CONFIG_EXPERT=y`. `CONFIG_IPC_NS` needs `CONFIG_SYSVIPC` or `CONFIG_POSIX_MQUEUE`. |
| procfs, sysfs, tmpfs, devpts | `CONFIG_PROC_FS`, `CONFIG_SYSFS`, `CONFIG_TMPFS`, `CONFIG_UNIX98_PTYS` | On in every Nerves system. |
| The BEAM running as root | | The Nerves default. Rootless containers aren't supported. |
| A writable directory for runtime state | | `/run/crunx` by default. `/run` is a tmpfs on Nerves. Change it with `config :crunx, state_dir: ...`. |

A spec can do without a namespace it doesn't have
(`Crunx.Spec.share_namespace/2`), but a container without its own mount and
PID namespace is not much of a container, and cleanup relies on the PID
namespace when there is no cgroup.

### Optional

| Feature | Kernel option | Without it |
| --- | --- | --- |
| Network namespaces | `CONFIG_NET_NS` | Containers must use `network: :host`. |
| cgroup v2 | `CONFIG_CGROUPS` | No resource limits, `pause/1`, `stats/1` or `pids/1`. Containers run with `cgroup: :none`, and a container whose processes escape their PID namespace's init can't be found again after a BEAM crash. |
| Process count limits | `CONFIG_CGROUP_PIDS` | No `:pids_max`. |
| Memory limits | `CONFIG_MEMCG` | No `:memory_max` and friends. |
| CPU weights | `CONFIG_CGROUP_SCHED`, `CONFIG_FAIR_GROUP_SCHED` | No `:cpu_weight`. |
| CPU quotas | `CONFIG_CFS_BANDWIDTH` | No `:cpu_max`. |
| CPU pinning | `CONFIG_CPUSETS` | No `:cpuset_cpus`. |
| `cgroup.kill` | Linux 5.14 or later | MuonTrap kills the container's processes one at a time instead of atomically. |
| Seccomp filters | `CONFIG_SECCOMP`, `CONFIG_SECCOMP_FILTER` | `Crunx.Spec.seccomp/2` fails the container start. |
| Device rules in `cgroup: :crun` mode | `CONFIG_CGROUP_BPF`, `CONFIG_BPF_SYSCALL` | Device nodes can still be created with `Crunx.Spec.device/6`, but access isn't restricted by cgroup. |
| User namespaces | `CONFIG_USER_NS` | No `Crunx.Spec.id_mappings/3`. Root in the container is root on the device, limited by capabilities and seccomp. |
| `/dev/mqueue` | `CONFIG_POSIX_MQUEUE` | Don't use `Crunx.Spec.mqueue_mount/1`. |

### Not used by Crunx, but you will probably want them

Crunx stops at the container runtime. The layers above it have their own
requirements, and these are the ones most Nerves systems lack:

| For | Kernel option |
| --- | --- |
| Layered images, or a writable layer over a read-only root filesystem | `CONFIG_OVERLAY_FS` |
| Giving a container its own network interface | `CONFIG_VETH`, usually with `CONFIG_BRIDGE` |
| NAT and port forwarding | `CONFIG_NETFILTER`, `CONFIG_NF_NAT`, `CONFIG_NF_TABLES` or the iptables options, and `nft` or `iptables` in the root filesystem |
| macvlan or ipvlan networking | `CONFIG_MACVLAN`, `CONFIG_IPVLAN` |
| Images as files | `CONFIG_BLK_DEV_LOOP`, `CONFIG_SQUASHFS` or `CONFIG_EROFS_FS` |

## Official Nerves systems

`nerves_system_qemu_aarch64` is what Crunx's integration tests run on. The
rest of this table is read from each system's kernel configuration and has
not been tested on hardware. Run `Crunx.Requirements.report/0` on yours.

| System | Runs containers | cgroup limits | Notes |
| --- | --- | --- | --- |
| `qemu_aarch64` 0.5 | yes (tested) | pids, memory, cpu weight, cpuset | No user namespaces, no `cpu_max`. |
| `rpi0_2`, `rpi3`, `rpi4` 2.1 | yes | pids, cpu weight, cpuset | Memory limits need `cgroup_enable=memory` on the kernel command line, see below. No `cpu_max`. |
| `rpi5` 2.1 | yes | pids, cpu weight, cpuset, `cpu_max` | Memory as above. |
| `rpi0` 2.1 | yes | pids, cpu weight | Memory as above. |
| `x86_64` 1.34 | yes | none | The kernel has no cgroup controllers configured. Containers run with `cgroup: :none`. |
| `bbb` 2.30 | **no** | | PID, UTS, IPC and network namespaces are turned off. |
| `mangopi_mq_pro` 0.17 | **no** | | `CONFIG_EXPERT=y` without `CONFIG_NAMESPACES`. |

None of the official systems have overlayfs or veth.

### Raspberry Pi and memory limits

The Raspberry Pi firmware adds `cgroup_disable=memory` to the kernel command
line. Add `cgroup_enable=memory` to `cmdline.txt` in your system (or a
`fwup.conf` override) to get the memory controller. It costs a little memory
and around a percent of performance, which is why it's off.

### `/sys/fs/cgroup`

Nerves doesn't mount cgroup v2 at boot. Some systems mount a tmpfs at
`/sys/fs/cgroup` as a place for cgroup v1 controllers. When the `:crunx`
application starts it calls `Crunx.Cgroup.setup/1`, which

1. mounts cgroup2 at `/sys/fs/cgroup` if there is no cgroup v2 hierarchy
   there (over the tmpfs if there is one),
2. delegates all controllers to child cgroups, and
3. creates `/sys/fs/cgroup/crunx`, the parent of all container cgroups.

If something else on your device mounts cgroup v1 controllers, those
controllers are not available to v2 and so not to Crunx. Set
`config :crunx, setup_cgroups: false` to take care of the hierarchy
yourself.

## Enabling what's missing

Missing kernel options mean a [custom
system](https://nerves.hexdocs.pm/customizing-systems.html). Start from the
system for your board, add the options to its `linux-x.y.defconfig` (or use
`make linux-menuconfig` followed by `make linux-update-defconfig`) and build
it. A fragment that covers everything on this page:

```
CONFIG_NAMESPACES=y
CONFIG_UTS_NS=y
CONFIG_IPC_NS=y
CONFIG_PID_NS=y
CONFIG_NET_NS=y
CONFIG_USER_NS=y
CONFIG_POSIX_MQUEUE=y
CONFIG_CGROUPS=y
CONFIG_MEMCG=y
CONFIG_CGROUP_PIDS=y
CONFIG_CGROUP_SCHED=y
CONFIG_FAIR_GROUP_SCHED=y
CONFIG_CFS_BANDWIDTH=y
CONFIG_CPUSETS=y
CONFIG_CGROUP_FREEZER=y
CONFIG_CGROUP_DEVICE=y
CONFIG_BPF_SYSCALL=y
CONFIG_CGROUP_BPF=y
CONFIG_SECCOMP=y
CONFIG_SECCOMP_FILTER=y
CONFIG_OVERLAY_FS=y
CONFIG_VETH=y
CONFIG_BRIDGE=y
```

Nothing has to be added to the Buildroot configuration for Crunx itself.

## Things that are different on a device

**The root filesystem is read-only.** Root filesystems for containers have to
live somewhere else: the application data partition (`/root` or `/data`), or
`/tmp` and `/run` if they fit in RAM. Crunx's own state is small and goes to
`/run/crunx`.

**The BEAM's umask is 077.** Directories you create for a container's root
filesystem from Elixir are only accessible by root unless you `File.chmod/2`
them. A container that runs as another user (`Crunx.Spec.user/4`) then fails
with "Permission denied" when it tries to execute anything.

**Borrowing the device's userland.** Without an image, a container can run
the device's own BusyBox by bind mounting the Nerves root filesystem
read-only into an empty directory. Crunx's tests do exactly that:

```elixir
rootfs = "/tmp/empty"
File.mkdir_p!(rootfs)
File.chmod!(rootfs, 0o755)

spec =
  Enum.reduce(~w(/bin /sbin /lib /usr), Crunx.Spec.new(args: ["/bin/sh", "-c", "echo hello"]), fn dir, spec ->
    Crunx.Spec.bind(spec, dir, dir, [:ro, :nosuid])
  end)

{:ok, {"hello\n", 0}} = Crunx.run(spec, rootfs: rootfs)
```

BusyBox on Nerves has few applets. `echo`, for example, only exists as a
shell builtin.

**Initramfs systems.** `pivot_root(2)` doesn't work when `/` is an initramfs.
If `Crunx.Requirements` reports `pivot_root` as missing, start containers
with `run: [no_pivot: true]`.

**A BEAM crash reboots the device** by default (erlinit), which takes care of
any container that might have been left behind. Where it doesn't, the
`:crunx` application removes leftovers when it starts. See `Crunx.Reaper`.

**New network namespaces aren't quite empty.** Kernels with tunnel drivers
built in put their fallback devices (`sit0`, `tunl0`, ...) next to `lo` in
every new namespace. That's harmless.
