# Changelog

## v0.1.0

Initial release.

* `Crunx.Spec` for building OCI runtime configurations
* `Crunx.run/2` for running a container to completion
* `Crunx.Container` for supervised containers on MuonTrap ports, with
  `exec`, signals, graceful stop, output handling, cgroup v2 limits,
  statistics, pause and resume
* `Crunx.Rootfs` and `Crunx.Network` behaviours as the extension points for
  images and networking
* `Crunx.Runtime` as the direct interface to the crun command line
* `Crunx.Requirements` to report what a kernel is missing
* Static crun 1.31, precompiled for x86_64, aarch64, 32-bit ARM and riscv64
